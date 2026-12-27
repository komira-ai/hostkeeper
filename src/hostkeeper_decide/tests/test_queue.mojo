# =============================================================================
# test_queue.mojo -- the order of the queue of services that wait for the one live rollout, and the place a desired
# version keeps in it.
# =============================================================================
#
# The port of the pure tests of crates/hostkeeper-coordinator/src/queue_tests.rs and queue_stuck_tests.rs. A Rust test
# is portable when it reaches only the decision, stages, live, queue, failed_hosts and the fleet model; the others run a
# `Farm` (group_decision_support.rs: a coordinator over an enrollment, its ops store and a clock, driven by
# heartbeats) or read the coordinator's `basis_of`, `desired_for` and `lock_fleet`, and are not ported:
#
# queue_tests.rs (Coordinator rig):
#   - a_group_with_no_policy_rolls_half_its_hosts_at_once_and_then_the_rest: heartbeats through the coordinator.
#   - an_explicit_max_updating_still_caps_the_hosts_updating_at_once: heartbeats through the coordinator.
#   - only_one_service_rolls_in_the_cluster_and_hostkeeper_is_one: heartbeats through the coordinator.
#   - waiting_services_are_ordered_by_when_their_versions_were_set: heartbeats, the coordinator's clock and its lock.
#   - a_halted_service_ahead_in_the_queue_does_not_hold_the_others: ops store marks (`seed_marks`).
#   - a_service_whose_hosts_all_defer_does_not_hold_the_queue: a heartbeat of the farm's daemon.
#   - a_group_limit_only_lowers_the_coordinators_and_the_status_names_the_holder: `basis_of`, `desired_for`,
#     `lock_fleet` and `plan_proto` of the coordinator.
#   - the_status_of_a_queued_plan_names_those_ahead_and_its_position: the same.
# queue_stuck_tests.rs (Coordinator rig):
#   - a_plan_that_waits_for_an_advance_does_not_hold_the_queue: heartbeats through the coordinator.
#   - a_plan_below_min_up_does_not_hold_the_queue: heartbeats through the coordinator.
#   - a_paused_plan_does_not_hold_the_queue: ops store marks (`seed_marks`).
#   - a_version_marked_bad_does_not_hold_the_queue: the ops store (`change`, an audit entry).
#   - a_service_with_a_failed_host_does_not_hold_the_queue: a heartbeat of the farm's daemon.
#   - a_finished_service_does_not_hold_the_queue: heartbeats through the coordinator.
#   - a_package_of_two_groups_queues_by_the_group_that_wants_it_now: heartbeats, the coordinator's clock and its lock.
#   - the_position_counts_only_those_ahead_that_get_no_place: `basis_of`, `desired_for`, `lock_fleet` and
#     `plan_proto` of the coordinator.
#
# What those tests reach of this package (`queue.live_others`, `cluster_is_live`, `ahead_of`, `orderable`,
# `live_elsewhere`) therefore has no test here; the three tests below reach `cluster.Cluster` alone.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_decide.cluster import Cluster, ClusterEntry, ClusterOrder
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.settings import FailedHosts, GroupName, GroupScope
from hostkeeper_decide.testing import version


def _queued(group: String, package: String, at_unix: Int, set_seq: Optional[Int]) raises -> ClusterEntry:
    """An entry of `package` in `group` that wants no version, set at `at_unix` under the number `set_seq`."""
    var def_ = ServiceDef(package, List[String]())
    def_.scope = Optional[GroupScope](
        GroupScope(GroupName.parse(group), Optional[Int](), 1, FailedHosts.STOP, False)
    )
    var entry = ClusterEntry(def_^, Optional[Desired]())
    entry.at_unix = UInt64(at_unix)
    entry.set_seq = set_seq
    return entry^


def _line(cluster: Cluster, entries: List[ClusterEntry]) raises -> String:
    """The entries as `group/package`, first in line of `cluster` first, joined by `,`."""
    var orders = List[ClusterOrder]()
    var place = List[Int]()
    for i in range(len(entries)):
        orders.append(cluster.order(entries[i]))
        place.append(i)
    # A stable sort by the order of the entry.
    for i in range(1, len(place)):
        var j = i
        while j > 0 and orders[place[j]] < orders[place[j - 1]]:
            var swapped = place[j]
            place[j] = place[j - 1]
            place[j - 1] = swapped
            j -= 1
    var out = String()
    for i in range(len(place)):
        if i > 0:
            out += ","
        out += entries[place[i]].def_.group().value().as_str() + "/" + entries[place[i]].def_.name
    return out^


def _one(entry: ClusterEntry) -> List[ClusterEntry]:
    var out = List[ClusterEntry]()
    out.append(entry.copy())
    return out^


def test_the_number_a_version_was_set_under_leads_the_queue() raises:
    """Proves: the number a desired version was set under is the first key of the queue: an entry with a lower number
    is ahead of one with a higher number whatever the group's last change, the group's name or the first-seen stamp say,
    an entry with no number is ahead of every numbered one, and entries with the same number fall to the group's last
    change, then the group's name. Catches a queue that orders by what each coordinator saw first, so that two
    coordinators on one database disagree, or one that puts a row no release numbered behind the numbered ones."""
    var entries = List[ClusterEntry]()
    entries.append(_queued("a", "late", 100, Optional[Int](9)))
    entries.append(_queued("z", "early", 900, Optional[Int](3)))
    entries.append(_queued("m", "none", 500, Optional[Int]()))
    entries.append(_queued("c", "same", 50, Optional[Int](9)))
    entries.append(_queued("b", "same", 100, Optional[Int](9)))
    var seen = Cluster().refreshed(entries.copy(), 1)
    assert_equal(_line(seen, entries), "m/none,z/early,c/same,a/late,b/same")
    # Seen first, the entry with the highest number is still behind the lower ones.
    var first = Cluster().refreshed(_one(entries[0]), 1)
    var later = first.refreshed(entries.copy(), 2)
    assert_equal(
        _line(later, entries),
        "m/none,z/early,a/late,c/same,b/same",
        "equal numbers fall to the stamp, the lower numbers stay ahead of it",
    )


def test_without_numbers_the_queue_is_the_one_it_was() raises:
    """Proves: over the files, where no entry has a number, the queue is what it always was: the first-seen stamp, then
    the group's last change, the group's name, the package's place in its group's list and its name. Catches a first
    key that reorders a coordinator no database numbers for."""
    var listed_later = _queued("b", "web", 100, Optional[Int]())
    listed_later.def_.priority = 1
    var listed_earlier = _queued("b", "zed", 100, Optional[Int]())
    listed_earlier.def_.priority = 2
    var entries = List[ClusterEntry]()
    entries.append(_queued("a", "web", 300, Optional[Int]()))
    entries.append(listed_later^)
    entries.append(listed_earlier^)
    entries.append(_queued("c", "web", 200, Optional[Int]()))
    var seen = Cluster().refreshed(_one(entries[0]), 1)
    var later = seen.refreshed(entries.copy(), 2)
    assert_equal(
        _line(later, entries),
        "a/web,b/zed,b/web,c/web",
        "the entry seen first, then the group's last change, then the earlier listed",
    )


def _entry(want: Optional[String]) raises -> ClusterEntry:
    """The entry of `web`, in no group, wanting the version `want` if it names one."""
    var wanted = Optional[Desired]()
    if want:
        wanted = Optional[Desired](Desired(version(want.value()), RoleLimits.max_updating_default(), RoleLimits()))
    return ClusterEntry(ServiceDef("web", List[String]()), wanted^)


def test_a_place_survives_a_moment_with_no_desired_version() raises:
    """Proves: the first-seen stamp of a desired version is kept across a take in which its package wants no version,
    and a version no entry wants is forgotten once its package wants one again. Catches a service that loses its place
    for a moment's absence of its desired state."""
    var first = Cluster().refreshed(_one(_entry(Optional[String]("2.0"))), 5)
    var absent = first.refreshed(_one(_entry(Optional[String]())), 9)
    var back = absent.refreshed(_one(_entry(Optional[String]("2.0"))), 12)
    var ready = _entry(Optional[String]("2.0"))
    assert_equal(first.stamp_of(ready), 5)
    assert_equal(back.stamp_of(ready), 5)

    var newer = back.refreshed(_one(_entry(Optional[String]("3.0"))), 20)
    assert_equal(newer.stamp_of(_entry(Optional[String]("3.0"))), 20)
    assert_equal(newer.stamp_of(ready), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
