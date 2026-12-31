# =============================================================================
# live.mojo -- which services' rollouts are live, and so take the farm's `--live-rollouts`.
# =============================================================================
#
# The port of `Why` (here `LiveWhy`), `Live`, `is_live`, `why_live` and `is_baking` of
# crates/hostkeeper-coordinator/src/live.rs. A service whose own rollout is not live is told `rollout_elsewhere` while
# that many others are, or while services set before it queue for the places. Only a service that is moving takes a
# place: one of its hosts runs an update, an order the coordinator sent it is outstanding, one of its plan's hosts bakes
# the desired version after an update the coordinator saw, or its plan is under way and nothing stops it and it has a
# host left that the decision can order now. A failed host does not make its service live. A service a halt holds at its
# desired version, a service at a version marked bad, and a plan held by its failed hosts order nothing until an
# operator acts, so they never hold another service's rollout. `live_elsewhere`, which asks this of every other
# service, is `queue.mojo`'s (it reads the cluster's entries).
# =============================================================================

from hostkeeper_wire import HostId, Outcome

from hostkeeper_decide.consider import heard
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet, HostEntry
from hostkeeper_decide.orderable import can_order
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.stages import current


@fieldwise_init
struct LiveWhy(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What makes a service's rollout live: the first of these found, in this order."""

    var _index: Int

    comptime UPDATING = LiveWhy(0)
    """A host's last word is an update of the service running."""
    comptime PROMOTION_PENDING = LiveWhy(1)
    """A host's last word is that it waits for the promotion of its update."""
    comptime ORDERED = LiveWhy(2)
    """An order the coordinator sent a host is outstanding, the operator does not hold the service on the host, and it
    is younger than `SILENT_UPDATE_AFTER`."""
    comptime BAKING = LiveWhy(3)
    """A host of the plan bakes the desired version after an update."""
    comptime PLAN_UNDER_WAY = LiveWhy(4)
    """The plan has started a host and has one left to order."""
    comptime QUEUED = LiveWhy(5)
    """Not live: the service waits for its turn in the queue and was set before the one it holds."""

    def as_str(self) -> StaticString:
        """The name of the variant, in snake case."""
        if self._index == 0:
            return "updating"
        if self._index == 1:
            return "promotion_pending"
        if self._index == 2:
            return "ordered"
        if self._index == 3:
            return "baking"
        if self._index == 4:
            return "plan_under_way"
        return "queued"

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Live(Copyable, Equatable, Movable):
    """Why a service's rollout is live, and the host that makes it so (none for `LiveWhy.PLAN_UNDER_WAY`)."""

    var why: LiveWhy
    """What it does."""
    var host: Optional[HostId]
    """The host, by node id."""

    def __init__(out self, why: LiveWhy, var host: Optional[HostId]):
        self.why = why
        self.host = host^

    @staticmethod
    def of(why: LiveWhy, var host: HostId) -> Self:
        """The reason `why`, made by the host `host`."""
        return Self(why, Optional[HostId](host^))

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why and self.host == other.host

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def is_live(def_: ServiceDef, want: Optional[Desired], fleet: Fleet, now: Int) -> Bool:
    """Whether the rollout of `def_` is live, and so takes one of the farm's `--live-rollouts` (`why_live`)."""
    return Bool(why_live(def_, want, fleet, now))


def why_live(def_: ServiceDef, want: Optional[Desired], fleet: Fleet, now: Int) -> Optional[Live]:
    """Why the rollout of `def_` is live, for its desired state `want`, at `now`; none when it is not. In order, the
    first host by node id within each: a host whose last word is an update running or its promotion pending, a host
    with an order outstanding, a host of the plan that bakes `want`'s version after an update the coordinator saw, and
    a plan under way that is neither halted nor at a version marked bad, nor held by its failed hosts, and has a host
    left that a rule before the plan's gate does not hold. The pairs a standing force orders are left out; a held
    host's promotion counts only while it is not held."""
    var service = def_.name
    var occupants = List[HostEntry]()
    var all = fleet.occupants_in(def_)
    for i in range(len(all)):
        if not fleet.is_forced_in(def_, all[i].id):
            occupants.append(all[i].copy())
    for i in range(len(occupants)):
        if occupants[i].host.is_updating(now):
            return Optional[Live](Live.of(LiveWhy.UPDATING, occupants[i].id.copy()))
    for i in range(len(occupants)):
        if occupants[i].host.is_promoting(now) and not fleet.is_held(service, occupants[i].id):
            return Optional[Live](Live.of(LiveWhy.PROMOTION_PENDING, occupants[i].id.copy()))
    var ordered = Optional[HostId]()
    var unseen = fleet.ordered_unseen_in(def_, now)
    for i in range(len(unseen)):
        if not fleet.is_forced_in(def_, unseen[i]) and fleet.order_is_live(service, unseen[i], now):
            if not ordered or unseen[i] < ordered.value():
                ordered = Optional[HostId](unseen[i].copy())
    for i in range(len(occupants)):
        if fleet.order_is_live(service, occupants[i].id, now):
            if not ordered or occupants[i].id < ordered.value():
                ordered = Optional[HostId](occupants[i].id.copy())
    if ordered:
        return Optional[Live](Live.of(LiveWhy.ORDERED, ordered.take()))
    if not want:
        return Optional[Live]()
    ref desired = want.value()
    if fleet.is_stopped_in(def_, desired.version):
        return Optional[Live]()
    var view = current(def_, desired, fleet, now)
    var baking = Optional[HostId]()
    for i in range(len(view.members)):
        ref member = view.members[i]
        if fleet.in_maintenance(member.id) or not _is_baking(def_, desired, fleet, member.id, now):
            continue
        if not baking or member.id < baking.value():
            baking = Optional[HostId](member.id.copy())
    if baking:
        return Optional[Live](Live.of(LiveWhy.BAKING, baking.take()))
    # A plan under way whose every host left to order is held by a rule before the plan's gate (a host's own halt, the
    # order of installs, a move) orders nobody: it is not live.
    var under_way = view.under_way() and can_order(def_, desired, view, fleet, now)
    if under_way and not view.failed_holds():
        return Optional[Live](Live(LiveWhy.PLAN_UNDER_WAY, Optional[HostId]()))
    return Optional[Live]()


def _is_baking(def_: ServiceDef, want: Desired, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether the host `id`, a host of the plan of `def_` with a word of the service its last heartbeat still lists,
    bakes the desired version `want` for `why_live`: it runs `want`'s version and has not yet beaten healthy as often
    as the bake needs, its update to that version did not fail, and the coordinator saw it move there (one it first
    heard, after it started, already settled at the version, proves no update by its bake)."""
    var host = heard(fleet, def_.name, id)
    if not host:
        return False
    var failed = False
    if host.value().beat.last_update:
        ref report = host.value().beat.last_update.value()
        failed = report.outcome == Outcome.FAILED and report.target == want.version
    return (
        not failed
        and not fleet.found_at(def_.name, id, want.version)
        and fleet.is_baking(def_.name, id, host.value(), want.version, def_.bake_beats, now)
    )
