# =============================================================================
# queue.mojo -- one service rolls at a time in the whole cluster, and the services that wait for it queue in the order
# their desired versions were set.
# =============================================================================
#
# The port of the functions over the cluster of crates/hostkeeper-coordinator/src/queue.rs (`Cluster.live_others`,
# `is_live`, `ahead_of` and `orderable`) and of `live_elsewhere` of live.rs, which asks them. The cluster itself
# (`Cluster`, `ClusterEntry`, `ClusterOrder`) is `cluster.mojo`'s, below the plan; these read the entries through the
# fleet and so sit above it, as free functions of a `Cluster`. A service is a package name: `hostkeeper` in every host
# group is one service. The queue's order is the number the desired version was set under, then the time the
# coordinator first saw it, then the group's last change, the group, the package's place in the group's list and its
# name. A coordinator that places by the rollout file (no groups) keeps no queue: it counts its services' live
# rollouts alone.
# =============================================================================

from hostkeeper_wire import HostId

from hostkeeper_decide.cluster import Cluster, ClusterOrder
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.live import Live, LiveWhy, why_live
from hostkeeper_decide.ordered import SMap, SSet
from hostkeeper_decide.orderable import can_order
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.stage_types import Wait
from hostkeeper_decide.stages import current


struct NamedLive(Copyable, Movable):
    """A service, and why its rollout is live (or `LiveWhy.QUEUED`): one item of what holds a rollout back."""

    var name: String
    """The service."""
    var live: Live
    """Why."""

    def __init__(out self, name: String, var live: Live):
        self.name = name.copy()
        self.live = live^


def live_others(cluster: Cluster, name: String, fleet: Fleet, now: Int) -> List[NamedLive]:
    """The services other than `name` whose rollouts are live, each once, by name, with why."""
    var out = List[NamedLive]()
    var seen = SSet()
    for i in range(len(cluster.entries)):
        ref entry = cluster.entries[i]
        if entry.def_.name == name:
            continue
        var live = why_live(entry.def_, entry.want, fleet, now)
        if live and seen.add(entry.def_.name):
            out.append(NamedLive(entry.def_.name, live.take()))
    return out^


def cluster_is_live(cluster: Cluster, name: String, fleet: Fleet, now: Int) -> Bool:
    """Whether the service `name` is live in any group."""
    var entries = cluster.of(name)
    for i in range(len(entries)):
        if why_live(entries[i].def_, entries[i].want, fleet, now):
            return True
    return False


def ahead_of(cluster: Cluster, name: String, fleet: Fleet, now: Int) -> List[String]:
    """The services queued ahead of `name`, first in line first, each once: those with work left whose rollout is not
    live and that something can still order (a service that is halted, at a version marked bad, paused, held by its
    failed hosts, waiting for an Advance or for `min_up`, or whose every host that has not started defers or is held
    by a rule before the plan's gate, takes no place), that were set before `name`. Empty when `name` has no entry."""
    # The place of the service is that of its entries something can order; a service with none holds the place of its
    # first entry.
    var entries = cluster.of(name)
    var ready = Optional[ClusterOrder]()
    var any = Optional[ClusterOrder]()
    for i in range(len(entries)):
        var order = cluster.order(entries[i])
        if not any or order < any.value():
            any = Optional[ClusterOrder](order.copy())
        if orderable(entries[i].def_, entries[i].want, fleet, now):
            if not ready or order < ready.value():
                ready = Optional[ClusterOrder](order.copy())
    if not any:
        return List[String]()
    var mine = ready.value().copy() if ready else any.value().copy()
    # The waiting services by their place; of entries at one place, the first.
    var places = List[ClusterOrder]()
    var names = List[String]()
    for i in range(len(cluster.entries)):
        ref entry = cluster.entries[i]
        if entry.def_.name == name:
            continue
        var order = cluster.order(entry)
        if not (order < mine) or not orderable(entry.def_, entry.want, fleet, now):
            continue
        var low = 0
        var high = len(places)
        while low < high:
            var mid = (low + high) // 2
            if places[mid] < order:
                low = mid + 1
            else:
                high = mid
        if low < len(places) and places[low] == order:
            continue
        places.insert(low, order^)
        names.insert(low, entry.def_.name.copy())
    var seen = SSet()
    var out = List[String]()
    for i in range(len(names)):
        if seen.add(names[i]):
            out.append(names[i].copy())
    return out^


def orderable(def_: ServiceDef, want: Optional[Desired], fleet: Fleet, now: Int) -> Bool:
    """Whether `def_`, wanted at `want`, waits for its turn: no live rollout, a desired version not on every host, and
    a host something can order now (not a plan that waits for an Advance or for `min_up`, and a host no rule before the
    plan's gate holds)."""
    if not want:
        return False
    ref desired = want.value()
    if fleet.is_stopped_in(def_, desired.version) or why_live(def_, want, fleet, now):
        return False
    var view = current(def_, desired, fleet, now)
    # A plan that waits for an operator's Advance, or whose next host would leave too few up, orders nobody now: it
    # holds no place, or it would hold every service behind it for good.
    var waiting = view.wait(def_, desired, fleet, now)
    var blocked = Bool(waiting) and (waiting.value() == Wait.MANUAL_ADVANCE or waiting.value() == Wait.BELOW_MIN_UP)
    return (
        not blocked
        and not view.finished()
        and not view.paused
        and not view.failed_holds()
        and can_order(def_, desired, view, fleet, now)
    )


def live_elsewhere(
    services: Services, wants: SMap[Desired], service: String, fleet: Fleet, now: Int
) -> Optional[List[NamedLive]]:
    """When `service` may not start a rollout now, the services that hold it, by name, each with why it is live or
    `LiveWhy.QUEUED`: its own rollout is not live, and as many other services' rollouts are live as the cluster lets be
    (`--live-rollouts`, which a group's `live_rollouts` can only lower), or the places left are the services set before
    it. A service is a package, in every group that lists it. None when it may start one. `wants` is the desired state
    of every service by name."""
    var own = services.get(service)
    var limit = fleet.live_rollouts()
    if own:
        limit = fleet.live_limit(own.value())
    var cluster = fleet.cluster()
    if cluster.is_empty():
        if own and why_live(own.value(), wants.get(service), fleet, now):
            return Optional[List[NamedLive]]()
        var others = List[NamedLive]()
        var defs = services.defs()
        for i in range(len(defs)):
            if defs[i].name == service:
                continue
            var live = why_live(defs[i], wants.get(defs[i].name), fleet, now)
            if live:
                others.append(NamedLive(defs[i].name, live.take()))
        if len(others) >= limit:
            return Optional[List[NamedLive]](others^)
        return Optional[List[NamedLive]]()
    if cluster_is_live(cluster, service, fleet, now):
        return Optional[List[NamedLive]]()
    var holding = live_others(cluster, service, fleet, now)
    var free = limit - len(holding)
    if free < 0:
        free = 0
    var ahead = ahead_of(cluster, service, fleet, now)
    if free > len(ahead):
        return Optional[List[NamedLive]]()
    for i in range(len(ahead)):
        holding.append(NamedLive(ahead[i], Live(LiveWhy.QUEUED, Optional[HostId]())))
    return Optional[List[NamedLive]](holding^)
