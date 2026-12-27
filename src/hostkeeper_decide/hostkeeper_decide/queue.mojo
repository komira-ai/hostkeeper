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
#
# This module holds no decision logic yet: the bodies are placeholders until the port.
# =============================================================================

from hostkeeper_decide.cluster import Cluster
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.live import Live
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services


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
    # placeholder until the port
    return List[NamedLive]()


def cluster_is_live(cluster: Cluster, name: String, fleet: Fleet, now: Int) -> Bool:
    """Whether the service `name` is live in any group."""
    # placeholder until the port
    return False


def ahead_of(cluster: Cluster, name: String, fleet: Fleet, now: Int) -> List[String]:
    """The services queued ahead of `name`, first in line first, each once: those with work left whose rollout is not
    live and that something can still order (a service that is halted, at a version marked bad, paused, held by its
    failed hosts, waiting for an Advance or for `min_up`, or whose every host that has not started defers or is held
    by a rule before the plan's gate, takes no place), that were set before `name`. Empty when `name` has no entry."""
    # placeholder until the port
    return List[String]()


def orderable(def_: ServiceDef, want: Optional[Desired], fleet: Fleet, now: Int) -> Bool:
    """Whether `def_`, wanted at `want`, waits for its turn: no live rollout, a desired version not on every host, and
    a host something can order now (not a plan that waits for an Advance or for `min_up`, and a host no rule before the
    plan's gate holds)."""
    # placeholder until the port
    return False


def live_elsewhere(
    services: Services, wants: SMap[Desired], service: String, fleet: Fleet, now: Int
) -> Optional[List[NamedLive]]:
    """When `service` may not start a rollout now, the services that hold it, by name, each with why it is live or
    `LiveWhy.QUEUED`: its own rollout is not live, and as many other services' rollouts are live as the cluster lets be
    (`--live-rollouts`, which a group's `live_rollouts` can only lower), or the places left are the services set before
    it. A service is a package, in every group that lists it. None when it may start one. `wants` is the desired state
    of every service by name."""
    # placeholder until the port
    return Optional[List[NamedLive]]()
