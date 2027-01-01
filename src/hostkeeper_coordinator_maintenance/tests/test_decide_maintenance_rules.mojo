# =============================================================================
# test_decide_maintenance_rules.mojo -- the rules that start a host's turn of a maintenance run (decide_maintenance.mojo).
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/decide_maintenance_tests.rs, each driven through the decision over a `Basis`
# (testing_decide.mojo: the fleet, the ops state and the kept reports the heartbeat of the engine reads; `tell` stands in for the
# heartbeat): a_batch_of_two_never_has_three_hosts_in_their_turn, groups_go_in_parallel_each_under_its_own_batch,
# no_host_is_taken_while_fewer_than_min_serving_plus_one_serve, an_unhealthy_host_does_not_count_as_serving,
# a_group_of_one_is_taken_only_by_a_run_that_takes_its_last_host, the_window_starts_no_host_outside_it_and_never_cuts_one_that_started,
# hosts_go_in_node_id_order, a_held_or_excluded_host_is_skipped_until_released, an_older_daemon_and_a_skipped_host_are_sent_no_maintain,
# a_host_moved_or_in_a_halted_group_is_not_started, a_silent_host_holds_back_no_other_host and
# hosts_in_no_group_are_one_pool_with_every_default.
# Not ported here: no_turn_starts_while_the_hosts_groups_cannot_be_read (the enrollment read of the heartbeat of the engine; it is in
# test_service_maintain_mac.mojo).
# Differences: the Rust drives `Maintenance.Schedule` to make the run; the tests store the run it would make (its hosts waiting, the
# group's table, `take_last_host`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceStep

from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.maintenance_runs import Kind, Skip, Step
from hostkeeper_coordinator_store.ops_state import Exclusion

from hostkeeper_coordinator_maintenance.decide_maintenance import Hold, Verdict
from hostkeeper_coordinator_maintenance.testing_decide import (
    Basis,
    UNIX,
    at_step,
    ids,
    join,
    joined,
    linux_only,
    linux_report,
    scheduled,
    table,
    waiting,
)

comptime DRAINING = MaintenanceStep.MAINTENANCE_STEP_DRAINING
comptime DONE = MaintenanceStep.MAINTENANCE_STEP_DONE
comptime HALTED = MaintenanceStep.MAINTENANCE_STEP_HALTED


# Proves: in a group of five with a run of batch 2, the first two hosts are ordered and the other three are not, however often they
# ask; once a host's daemon reports its turn done, the next host is ordered, and at no heartbeat are more than two hosts between
# staging and done. Catches: a batch that counts only the hosts its own heartbeat sees, or that frees a place before the host's turn
# has ended.
def test_a_batch_of_two_never_has_three_hosts_in_their_turn() raises:
    var b = Basis()
    b.policy = table(1, 1)
    var hosts = ids("h1", "h2", "h3", "h4", "h5")
    scheduled(b, hosts, "web", linux_only())
    b.state.maintenance_runs[0].batch = Optional[UInt32](2)
    # In the second round h1 and h2 are sent their own order again (their daemons have not reported it), and nobody else is ordered.
    for _round in range(2):
        for i in range(len(hosts)):
            assert_equal(b.starts(hosts[i]), i < 2, hosts[i])
            assert_true(len(b.in_turn()) <= 2)
    assert_equal(joined(b.in_turn()), "h1 h2")

    _ = b.tell("h1", at_step(DRAINING))
    assert_false(b.starts("h3"), "h1 still holds its place")
    _ = b.tell("h1", at_step(DONE))
    assert_true(b.starts("h3"))
    assert_false(b.starts("h4"))
    assert_equal(joined(b.in_turn()), "h2 h3")


# Proves: a run over hosts of two groups, each of batch 1, orders one host of each group at once: the batch is counted per group,
# and a group's full batch holds back no host of another group. Catches: a batch counted over the whole run, which would leave the
# second group waiting.
def test_groups_go_in_parallel_each_under_its_own_batch() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("a1", "a2"), "alpha", linux_only())
    join(b, ids("b1", "b2"), "beta", linux_only())

    assert_true(b.starts("a1"))
    assert_false(b.starts("a2"), "alpha's batch of 1 is taken")
    assert_true(b.starts("b1"), "beta's batch is its own")
    assert_false(b.starts("b2"))
    assert_equal(joined(b.in_turn()), "a1 b1")


# Proves: in a group of two with `min_serving` 1 and a batch of 2, the first host is taken (two serve) and the second is not while
# the first is staging or draining (one serves), nor while it is halted (which also halts the group's run); once the first is done,
# the second is taken. Catches: a serving count that counts a host in its turn as serving because it still heartbeats, or a halted
# host as serving.
def test_no_host_is_taken_while_fewer_than_min_serving_plus_one_serve() raises:
    var b = Basis()
    b.policy = table(2, 1)
    scheduled(b, ids("h1", "h2"), "web", linux_only())

    assert_true(b.starts("h1"))
    assert_false(b.starts("h2"), "h1 staging does not serve")
    var steps: List[Int] = [DRAINING, HALTED]
    for i in range(len(steps)):
        _ = b.tell("h1", at_step(steps[i]))
        assert_false(b.starts("h2"), "h1 does not serve")
    b.state.maintenance_runs[0].hosts[0].step = Step.DONE
    _ = b.tell("h1", linux_report())
    assert_true(b.starts("h2"))


# Proves: a host whose service reports unhealthy does not count as serving: in a group of three with `min_serving` 2, no host is
# taken while one of the three is unhealthy, and the first is taken once all three are healthy. Catches: a serving count that counts
# every live host, healthy or not.
def test_an_unhealthy_host_does_not_count_as_serving() raises:
    var b = Basis()
    b.policy = table(1, 2)
    scheduled(b, ids("h1", "h2", "h3"), "web", linux_only())

    b.hear("h3", linux_report(), healthy=False)
    assert_false(b.starts("h1"), "two serve, three are needed")
    b.hear("h3", linux_report())
    assert_true(b.starts("h1"))


# Proves: a group of one host, whose `min_serving` 1 holds it back, is taken by a run that may take a group's last host, and not by
# one that may not. Catches: a last host that a run which said so can never take, or one taken without it.
def test_a_group_of_one_is_taken_only_by_a_run_that_takes_its_last_host() raises:
    var b = Basis()
    b.policy = table(1, 1)
    scheduled(b, ids("h1"), "web", linux_only(), False)
    assert_false(b.starts("h1"), "the run may not take the last host")

    b.state.maintenance_runs[0].take_last_host = True
    assert_true(b.starts("h1"))


# Proves: no host starts before the run's window opens or after it ends, a host starts inside it, and a host that started before
# the window ended is still sent its order and still moves through its steps after it ended. Catches: a window read only at Schedule,
# or one that cuts a host already in its turn.
def test_the_window_starts_no_host_outside_it_and_never_cuts_one_that_started() raises:
    var b = Basis()
    b.policy = table(2, 0)
    scheduled(b, ids("h1", "h2"), "web", linux_only())
    b.state.maintenance_runs[0].window_start_unix = UNIX + 100
    b.state.maintenance_runs[0].window_end_unix = UNIX + 200
    assert_false(b.starts("h1"), "before the window opens")
    assert_equal(b.verdict("h1").hold, Hold.WINDOW)

    b.state.maintenance_runs[0].window_start_unix = UNIX - 100
    b.state.maintenance_runs[0].window_end_unix = UNIX + 100
    assert_true(b.starts("h1"), "inside the window")

    b.state.maintenance_runs[0].window_start_unix = UNIX - 200
    b.state.maintenance_runs[0].window_end_unix = UNIX - 100
    assert_false(b.starts("h2"), "after the window ends")
    assert_true(b.starts("h1"), "h1 started: its order is sent again")
    _ = b.tell("h1", at_step(DRAINING))
    assert_equal(joined(b.steps()), "h1:draining h2:waiting")


# Proves: hosts go by node id: with a batch of 1, hosts that ask before a host with a lower node id are not ordered, and the next
# place goes to the next node id; a host with a lower id that cannot go now (held) does not hold back the one after it.
# Catches: places given to whichever host asks first.
def test_hosts_go_in_node_id_order() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("a1", "b1", "c1", "d1"), "web", linux_only())

    assert_false(b.starts("c1"))
    assert_false(b.starts("b1"))
    assert_true(b.starts("a1"))
    _ = b.tell("a1", at_step(DONE))
    assert_false(b.starts("c1"))
    b.state.holds.append(HoldMark("web", HoldScope.host("b1"), "held", "operator", 0))
    assert_true(b.starts("c1"), "b1 is held: c1 is next")
    assert_equal(joined(b.in_turn()), "c1")


# Proves: a host that waits in a run is not started while a hold stands on it for any package, nor while it is excluded from one,
# and is started once the hold is released and the exclusion lifted. Catches: holds and exclusions read only at Schedule, so a hold
# set after it does not stop the host.
def test_a_held_or_excluded_host_is_skipped_until_released() raises:
    var b = Basis()
    b.policy = table(1, 0)
    scheduled(b, ids("h1"), "web", linux_only())
    b.state.holds.append(HoldMark("web", HoldScope.host("h1"), "held", "operator", 0))
    assert_false(b.starts("h1"), "held")
    assert_equal(b.verdict("h1").hold, Hold.HELD)
    b.state.holds = List[HoldMark]()

    b.state.excluded.append(Exclusion("db", "h1", "broken"))
    assert_false(b.starts("h1"), "excluded")
    assert_equal(b.verdict("h1").hold, Hold.EXCLUDED)
    b.state.excluded = List[Exclusion]()
    assert_true(b.starts("h1"))


# Proves: a host whose daemon does not announce `maintenance-v1` is sent no `maintain`, even when a run holds it waiting; and a host
# the run left out (skipped) is never ordered, even once its daemon announces it. Catches: an order to a daemon that cannot read it,
# or a skipped host ordered later.
def test_an_older_daemon_and_a_skipped_host_are_sent_no_maintain() raises:
    var b = Basis()
    b.policy = table(2, 0)
    scheduled(b, ids("h1", "h2"), "web", linux_only())
    b.state.maintenance_runs[0].hosts[1].step = Step.SKIPPED
    b.state.maintenance_runs[0].hosts[1].skipped_because = Optional[Skip](Skip.NO_MAINTENANCE_V1)

    b.hear("h1", linux_report(), announces=False)
    var older = b.heard("h1")
    assert_equal(older.kind, Verdict.WAITS)
    assert_equal(older.hold, Hold.NO_FEATURE)
    assert_false(b.starts("h2"), "skipped")
    assert_equal(b.verdict("h2").kind, Verdict.FREE)
    assert_true(b.starts("h1"), "the same host announcing it")


# Proves: a host moved to another group while it waits is not started, and nor is a host whose group's run halted (a host of the
# group halted). Catches: a host taken by the rules of a group it left, or a run that goes on after a halt.
def test_a_host_moved_or_in_a_halted_group_is_not_started() raises:
    var b = Basis()
    b.policy = table(3, 0)
    scheduled(b, ids("h1", "h2", "h3"), "web", linux_only())
    b.enroll("h3", "beta")
    assert_false(b.starts("h3"), "its group changed")
    assert_equal(b.verdict("h3").hold, Hold.GROUP_CHANGED)

    b.state.maintenance_runs[0].hosts[0].step = Step.HALTED
    assert_false(b.starts("h2"), "h1 halted the group")
    assert_equal(b.verdict("h2").hold, Hold.HALTED)
    assert_equal(joined(b.steps()), "h1:halted h2:waiting h3:waiting")


# Proves: a host the coordinator has not heard within its liveness bound, one it has not heard since it started, and a row whose id
# is no host id, neither count as serving nor hold back the hosts after them: with the lowest node ids among them, the next host is
# started; the silent host, heard again, waits for the batch. Catches: a silent or unknown host that keeps the first place forever,
# so its group never goes on.
def test_a_silent_host_holds_back_no_other_host() raises:
    var b = Basis()
    b.policy = table(1, 1)
    scheduled(b, ids("h1", "h2", "h3"), "web", linux_only())
    b.state.maintenance_runs[0].hosts.insert(0, waiting("Not A Host", "web", Kind.LINUX))
    b.state.maintenance_runs[0].hosts.insert(0, waiting("h0", "web", Kind.LINUX))
    b.now = 2100
    b.hear("h3", linux_report())
    assert_true(b.starts("h2"), "h1 is silent: h2 is next, and h2 and h3 serve")
    assert_false(b.starts("h1"), "the batch is taken")
    assert_equal(joined(b.in_turn()), "h2")


# Proves: hosts in no group are one pool with every default (a batch of 1, `min_serving` 1): a run of one such host does not start
# it while it is the only host in no group the coordinator has heard, and starts it once a second one is heard. Catches: a host in no
# group taken with no serving count, or never taken because no group policy is found for it.
def test_hosts_in_no_group_are_one_pool_with_every_default() raises:
    var b = Basis()
    scheduled(b, ids("l1"), "", linux_only(), False)
    b.state.maintenance_runs[0].take_last_host = False
    assert_equal(b.state.maintenance_runs[0].hosts[0].host_group, "")

    assert_false(b.starts("l1"), "one host in no group serves; two are needed")
    assert_equal(b.verdict("l1").hold, Hold.SERVING)
    b.hear("l2", linux_report())
    assert_true(b.starts("l1"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
