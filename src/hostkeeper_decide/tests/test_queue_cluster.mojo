# =============================================================================
# test_queue_cluster.mojo -- the queue over the packages of several host groups: which services hold a rollout back
# and which wait ahead of one.
# =============================================================================
#
# New behaviour tests (no Rust test of queue_tests.rs or queue_stuck_tests.rs reaches them without a coordinator's
# rig) of `live_others`, `cluster_is_live`, `ahead_of`, `orderable` and the cluster branch of `live_elsewhere`
# (crates/hostkeeper-coordinator/src/queue.rs and live.rs). The fleet is built by hand: one host for each group, which
# runs its package at 1.0, and the cluster of the packages set under the numbers the tests give.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_decide.cluster import ClusterEntry
from hostkeeper_decide.consts import MAX_COUNT, QUIET_START
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.live import LiveWhy
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.queue import NamedLive, ahead_of, cluster_is_live, live_elsewhere, live_others, orderable
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import FailedHosts, GroupName, GroupScope
from hostkeeper_decide.testing import beat, id, native, version

comptime NOW: Int = 2_010


def _want(target: String) raises -> Desired:
    return Desired(version(target), RoleLimits.max_updating_default(), RoleLimits())


def _def(group: String, package: String) raises -> ServiceDef:
    """The package `package` of the group `group`, which runs on the hosts recorded under the group's name."""
    var def_ = ServiceDef(package, [group])
    def_.scope = Optional[GroupScope](
        GroupScope(GroupName.parse(group), Optional[Int](), MAX_COUNT, FailedHosts.STOP, False)
    )
    return def_^


struct _Rig(Movable):
    """A fleet of one host for each package, and the cluster of the packages, in the order the caller made them."""

    var fleet: Fleet
    var wants: SMap[Desired]
    var entries: List[ClusterEntry]

    def __init__(out self):
        self.fleet = Fleet(0, QUIET_START)
        self.wants = SMap[Desired]()
        self.entries = List[ClusterEntry]()

    def add(mut self, group: String, package: String, seq: Int, running: String, target: String) raises:
        """The package `package` of `group` wanting `target`, set under the number `seq`, on one host that runs
        `running`."""
        var host = id(group + "-host")
        self.fleet.record_named_in(package, host^, group, beat(running), NOW)
        var want = _want(target)
        self.wants.put(package, want.copy())
        var entry = ClusterEntry(_def(group, package), Optional[Desired](want^))
        entry.set_seq = Optional[Int](seq)
        self.entries.append(entry^)

    def build(mut self) raises -> Fleet:
        """The fleet picked by native releases, with the cluster kept."""
        var out = native(self.fleet, self.wants)
        out.set_cluster(self.entries.copy(), NOW)
        return out^


def _text(found: Optional[List[NamedLive]]) -> String:
    """`none`, or each service that holds the rollout back as `name:why`, with `@host` when a host makes it so, joined
    by `,`."""
    if not found:
        return String("none")
    var out = String()
    for i in range(len(found.value())):
        ref item = found.value()[i]
        if i > 0:
            out += ","
        out += item.name + ":" + String(item.live.why.as_str())
        if item.live.host:
            out += "@" + item.live.host.value().as_str()
    return out^


def _joined(names: List[String]) -> String:
    var out = String()
    for i in range(len(names)):
        if i > 0:
            out += ","
        out += names[i]
    return out^


def _elsewhere(rig: _Rig, fleet: Fleet, package: String) raises -> String:
    return _text(live_elsewhere(Services(), rig.wants, package, fleet, NOW))


def test_a_service_waits_behind_the_services_set_before_it() raises:
    """Proves: with one live rollout allowed and every service still to roll, a service queues behind each service set
    before it, named `queued` and in the order they were set, and the first set rolls at once; two live rollouts let the
    second roll as well. Catches a queue that lets the later service roll first, lists
    those ahead of it in another order, or names no one for the status of the plan."""
    var rig = _Rig()
    rig.add("alpha", "p", 1, "1.0", "2.0")
    rig.add("bravo", "q", 2, "1.0", "2.0")
    rig.add("charlie", "r", 3, "1.0", "2.0")
    var fleet = rig.build()
    var cluster = fleet.cluster()
    assert_equal(_joined(ahead_of(cluster, "p", fleet, NOW)), "")
    assert_equal(_joined(ahead_of(cluster, "q", fleet, NOW)), "p")
    assert_equal(_joined(ahead_of(cluster, "r", fleet, NOW)), "p,q")
    assert_equal(_joined(ahead_of(cluster, "unlisted", fleet, NOW)), "", "a service with no entry is behind none")
    assert_equal(_elsewhere(rig, fleet, "p"), "none")
    assert_equal(_elsewhere(rig, fleet, "q"), "p:queued")
    assert_equal(_elsewhere(rig, fleet, "r"), "p:queued,q:queued")
    fleet.set_live_rollouts(2)
    assert_equal(_elsewhere(rig, fleet, "q"), "none", "two live rollouts leave the place of the first behind it free")
    assert_equal(_elsewhere(rig, fleet, "r"), "p:queued,q:queued", "and the third still waits for both")


def test_a_service_with_a_rollout_live_holds_the_services_behind_it() raises:
    """Proves: a service with a host that has an order outstanding is live, in whichever group that is: the services
    set after it are held by it, named with why and the host, `live_others` names each service once, and the service
    itself is held by nothing. Catches a cluster that counts a live rollout as no place, or holds the live service back
    for its own rollout."""
    var rig = _Rig()
    rig.add("alpha", "p", 1, "1.0", "2.0")
    rig.add("bravo", "q", 2, "1.0", "2.0")
    var fleet = rig.build()
    fleet.order("p", id("alpha-host"), version("2.0"), NOW)
    var cluster = fleet.cluster()
    assert_true(cluster_is_live(cluster, "p", fleet, NOW))
    assert_false(cluster_is_live(cluster, "q", fleet, NOW))
    var others = live_others(cluster, "q", fleet, NOW)
    assert_equal(len(others), 1)
    assert_equal(others[0].name, "p")
    assert_true(others[0].live.why == LiveWhy.ORDERED)
    assert_equal(len(live_others(cluster, "p", fleet, NOW)), 0)
    assert_equal(_elsewhere(rig, fleet, "p"), "none")
    assert_equal(_elsewhere(rig, fleet, "q"), "p:ordered@alpha-host")


def test_a_service_with_nothing_left_to_order_holds_no_place() raises:
    """Proves: a service whose every host already runs its desired version, and one that wants no version, takes no
    place in the queue: the service set after it rolls at once. Catches a finished service, or one with no desired
    state, that holds the queue for good."""
    var rig = _Rig()
    rig.add("alpha", "p", 1, "2.0", "2.0")
    rig.add("bravo", "q", 2, "1.0", "2.0")
    var fleet = rig.build()
    assert_false(orderable(rig.entries[0].def_, rig.entries[0].want, fleet, NOW))
    assert_true(orderable(rig.entries[1].def_, rig.entries[1].want, fleet, NOW))
    assert_false(orderable(rig.entries[1].def_, Optional[Desired](), fleet, NOW), "no desired state")
    var cluster = fleet.cluster()
    assert_equal(_joined(ahead_of(cluster, "q", fleet, NOW)), "")
    assert_equal(_elsewhere(rig, fleet, "q"), "none")


def test_a_package_of_two_groups_takes_the_place_of_the_group_that_can_order_it() raises:
    """Proves: a package listed by two groups queues by the earlier of the entries something can order: the entry of
    the first group is set before the other service but has nothing left to order, so the package waits behind that
    service, not before it. Catches a package that keeps the place of its first entry, though that group is done."""
    var rig = _Rig()
    rig.add("alpha", "web", 1, "2.0", "2.0")
    rig.add("bravo", "db", 2, "1.0", "2.0")
    rig.add("charlie", "web", 3, "1.0", "2.0")
    var fleet = rig.build()
    var cluster = fleet.cluster()
    assert_equal(_joined(ahead_of(cluster, "web", fleet, NOW)), "db")
    assert_equal(_joined(ahead_of(cluster, "db", fleet, NOW)), "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
