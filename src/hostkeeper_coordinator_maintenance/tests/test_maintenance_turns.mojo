# =============================================================================
# test_maintenance_turns.mojo -- how a host's turn of a run ends, from what its daemon reports in its heartbeats (service_maintain.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_turns_tests.rs (docs/design/maintenance-updates.md, sections 5.3, 5.4, 5.6, 5.7),
# each through a real heartbeat over `MaintainSeams`: a_done_host_holds_its_place_until_its_groups_bake_beats,
# a_group_that_bakes_for_no_beat_frees_the_place_at_done, a_deferred_host_is_offered_again_after_the_others_under_a_new_order,
# a_deferred_host_waits_a_backoff_that_grows_with_each_deferral, no_host_is_offered_once_the_window_ends_and_the_unstarted_are_not_reached,
# a_cancel_ends_the_unstarted_hosts_not_reached_and_lets_a_started_one_finish, a_halt_stops_new_hosts_in_its_group_only_and_keeps_its_place,
# a_host_not_back_holds_its_place_until_its_report_moves_it_on, a_host_offered_again_as_often_as_an_order_id_allows_is_not_offered_more,
# a_start_under_a_stale_order_id_stores_and_sends_nothing, a_bake_count_that_cannot_be_stored_counts_again_at_the_next_beat,
# a_host_that_defers_after_a_cancel_is_shown_not_reached, a_host_in_two_runs_holds_one_place_and_bakes_only_out_of_its_turn,
# a_deferred_host_in_its_backoff_holds_back_no_waiting_host and a_bake_decided_on_a_run_that_moved_writes_nothing (15 of 15); New:
# a_bake_decided_on_a_turn_that_changed_writes_nothing (the two guards of `store_bakes` the Rust runs in one closure).
# Differences: the Rust test of the last runs a change of the run list between the read of a bake and its store (`interleave`); here the
# read (`baked`) and the store (`store_bakes`) are two calls, and the run list is changed between them.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceStep
from hostkeeper_proto.operator_maintenance import MaintenanceHostStep, MaintenanceState

from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.maintenance_runs import Kind, Run, RunHost, Step

from hostkeeper_coordinator_fleet.seams import MaintainNext

from hostkeeper_coordinator_maintenance.decide_maintenance_fold import baked
from hostkeeper_coordinator_maintenance.maintenance_runs import MAX_OFFERED_AGAIN, ended_at, halted_groups
from hostkeeper_coordinator_maintenance.maintenance_tables import group_policies
from hostkeeper_coordinator_maintenance.service_maintain import start_turn, store_bakes
from hostkeeper_coordinator_maintenance.testing_calls import (
    GROUP,
    MaintRig,
    UNIX,
    batch_policy,
    group_request,
    hosts_request,
    ids,
    of_kinds,
    run_of,
    same_runs,
    waiting,
)
from hostkeeper_coordinator_maintenance.testing_engine import (
    ORDER,
    ORDER_2,
    ORDER_3,
    RUN,
    at_step,
    group_with,
    linux_report,
    maintain_id,
    ordered,
    plain_ordered,
    report_at,
    scheduled,
    since,
    starts,
    steps,
    steps_audited,
    tell,
    tell_as,
    turn_of,
)
from hostkeeper_decide.ordered import SMap

comptime _S = MaintenanceStep


def _hosts(*names: String) -> List[String]:
    var out = List[String]()
    for n in names:
        out.append(String(n))
    return out^


def _baking(table_batch: UInt32, table_serving: UInt32, bake_beats: UInt32, hosts: List[String]) raises -> MaintRig:
    """The group `GROUP` of the table given, `bake_beats` and `hosts`, each heard, and a run of the group scheduled now that may take its
    last host."""
    var policy = batch_policy(table_batch, table_serving)
    policy.bake_beats = bake_beats
    return scheduled(policy^, hosts)


def _bake(rig: MaintRig, host: String) raises -> String:
    var held = turn_of(rig, host)
    return held.step.as_str() + ":" + String(held.baked_beats)


# Proves (section 5.7, the row `done`; section 5.6): in a group whose `bake_beats` is 2, a host whose daemon reports its turn done holds
# its batch place, so the next host is not started, until it has sent two healthy heartbeats in a row after the one that reported it
# done; an unhealthy heartbeat between starts the count again; then the next host starts (the baking host counts as serving, with
# `min_serving` 1). The count is stored with no audit entry; the end of the bake is audited `maintenance_step` `baked` once, and later
# heartbeats write nothing.
# Catches: a done host that frees its place at once (the next host drained before the first was proven healthy), a bake that counts the
# heartbeat that reported done or one that was not healthy, and a write and an audit entry at every heartbeat after it.
def test_a_done_host_holds_its_place_until_its_groups_bake_beats() raises:
    var rig = _baking(1, 1, 2, _hosts("h1", "h2"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_equal(_bake(rig, "h1"), "done:0", "the done beat is not counted")
    assert_false(starts(rig, "h2"), "h1 bakes: its place is held")

    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_equal(_bake(rig, "h1"), "done:1")
    assert_false(starts(rig, "h2"), "one beat of two")
    _ = tell_as(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE), healthy=False)
    assert_equal(_bake(rig, "h1"), "done:0", "an unhealthy beat starts again")
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_false(starts(rig, "h2"), "one beat of two again")
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_equal(_bake(rig, "h1"), "done:2")
    assert_true(starts(rig, "h2"), "h1 baked: the place is free")

    var run = "run " + String(RUN)
    var audited = steps_audited(rig, "h1")
    assert_equal(len(audited), 2)
    assert_equal(audited[0], run + " done")
    assert_equal(audited[1], run + " baked")
    var before = rig.runs()
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    _ = tell_as(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE), healthy=False)
    assert_true(same_runs(rig.runs(), before), "a baked host is left")
    assert_equal(len(steps_audited(rig, "h1")), 2)


# Proves: in a group whose `bake_beats` is 0, a done host frees its place at the heartbeat that reports it done, and nothing is counted
# or audited for it.
# Catches: a bake of zero that still holds a place for a heartbeat, or that writes a count.
def test_a_group_that_bakes_for_no_beat_frees_the_place_at_done() raises:
    var rig = _baking(1, 0, 0, _hosts("h1", "h2"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_true(starts(rig, "h2"))
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_equal(turn_of(rig, "h1").baked_beats, 0)
    var audited = steps_audited(rig, "h1")
    assert_equal(len(audited), 1)
    assert_equal(audited[0], "run " + String(RUN) + " done")


# Proves (section 5.7, the row `deferred`; section 5.3): a host whose daemon reports its turn deferred, with its reason stored, frees its
# place and does not halt the run: the next host is started. Once its backoff has passed it is still offered only after the hosts that
# wait, and when they are done it is sent a new order, `maintain-<run id>-2` with try 1, its offer counted and its reason cleared. Its
# daemon's record of the first offer (deferred) does not take it back to deferred, and the new order is sent again until the daemon
# names it; then its step follows that order's record.
# Catches: a deferred host that keeps its place or halts its group, a deferred host offered before the others, one offered under its
# first order id (which its daemon answers with the end of that turn again, so it would never run), and a stale record that folds it
# back.
def test_a_deferred_host_is_offered_again_after_the_others_under_a_new_order() raises:
    var rig = scheduled(batch_policy(1, 0), _hosts("h1", "h2", "h3"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED, "stage: exit 75"))
    var held = turn_of(rig, "h1")
    assert_true(held.step == Step.DEFERRED)
    assert_equal(held.reason, "stage: exit 75")
    since(rig, "h1", UNIX - 10_000)
    assert_false(
        Bool(ordered(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED))), "the hosts that wait go first"
    )
    assert_true(starts(rig, "h2"), "h1 holds no place")
    _ = tell(rig, "h2", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_false(Bool(ordered(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED))), "h3 still waits")
    assert_true(starts(rig, "h3"))
    _ = tell(rig, "h3", at_step(_S.MAINTENANCE_STEP_DONE))

    var order = tell(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED))
    assert_true(Bool(order))
    assert_equal(order.value().order_id, String(ORDER_2))
    assert_equal(order.value().order_try, 1)
    held = turn_of(rig, "h1")
    assert_true(held.step == Step.STAGING)
    assert_equal(held.offered_again, 1)
    assert_equal(held.reason, "")
    assert_equal(
        ordered(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED)).value(),
        String(ORDER_2),
        "the first offer's record: the second offer is sent again",
    )
    assert_true(turn_of(rig, "h1").step == Step.STAGING)
    assert_false(Bool(ordered(rig, "h1", report_at(String(ORDER_2), _S.MAINTENANCE_STEP_DRAINING))))
    assert_true(turn_of(rig, "h1").step == Step.DRAINING)


# Proves: a deferred host waits its group's `defer_backoff` (300 s, doubling, by default) from the time it deferred: not one second
# less; the first deferral 300 s, the second 600 s, each offer under the next order id.
# Catches: a deferred host offered again at its next heartbeat, so a stage that fails at once (a full disk) is ordered in a loop, and
# a backoff that does not grow.
def test_a_deferred_host_waits_a_backoff_that_grows_with_each_deferral() raises:
    var rig = scheduled(batch_policy(1, 0), _hosts("h1"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED))
    assert_false(Bool(ordered(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED))), "deferred just now")
    since(rig, "h1", UNIX - 299)
    assert_false(Bool(ordered(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED))), "a second short")
    since(rig, "h1", UNIX - 300)
    assert_equal(ordered(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED)).value(), String(ORDER_2))

    _ = tell(rig, "h1", report_at(String(ORDER_2), _S.MAINTENANCE_STEP_DEFERRED))
    assert_true(turn_of(rig, "h1").step == Step.DEFERRED)
    since(rig, "h1", UNIX - 599)
    assert_false(
        Bool(ordered(rig, "h1", report_at(String(ORDER_2), _S.MAINTENANCE_STEP_DEFERRED))), "the second deferral waits 600 s"
    )
    since(rig, "h1", UNIX - 600)
    assert_equal(ordered(rig, "h1", report_at(String(ORDER_2), _S.MAINTENANCE_STEP_DEFERRED)).value(), String(ORDER_3))
    assert_equal(turn_of(rig, "h1").offered_again, 2)


# Proves (section 5.7, the row `not reached`, by the window): once the run's window has ended, a deferred host whose backoff has
# passed, and a host that waits, are sent nothing, and `Get` shows both not reached since the window's end, the deferred one with its
# reason; the run is `window_ended`.
# Catches: a deferred host offered again after its window, and hosts shown waiting in a run that can no longer start them.
def test_no_host_is_offered_once_the_window_ends_and_the_unstarted_are_not_reached() raises:
    var rig = scheduled(
        batch_policy(1, 0), _hosts("h1", "h2", "h3"), window_start=UNIX - 100, window_end=UNIX + 100
    )
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED, "drain: deadline"))
    since(rig, "h1", UNIX - 10_000)
    var held = rig.runs()
    held[0].window_start_unix = UNIX - 200
    held[0].window_end_unix = UNIX - 1
    rig.store_runs(held^)
    assert_false(
        Bool(ordered(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED, "drain: deadline")))
    )
    assert_false(starts(rig, "h2"))

    var got = rig.get(String(RUN))
    assert_equal(got.run.value().state.value, MaintenanceState.MAINTENANCE_STATE_WINDOW_ENDED)
    assert_equal(len(got.hosts), 3)
    var want_reason: List[String] = ["drain: deadline", "", ""]
    var want_id: List[String] = ["h1", "h2", "h3"]
    for i in range(3):
        assert_equal(got.hosts[i].host_id, want_id[i])
        assert_equal(got.hosts[i].step.value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_NOT_REACHED)
        assert_equal(got.hosts[i].since_unix, UNIX - 1)
        assert_equal(got.hosts[i].reason, want_reason[i])


# Proves (section 5.7, the row `not reached`, by a cancel): `Cancel` of a run ends the host that waits and the one deferred as not
# reached, and neither is sent anything after (the deferred one with its backoff passed); the host in its turn finishes it from its own
# reports.
# Catches: a deferred host left to be offered again by a cancelled run, and a cancel that cuts a host in its turn.
def test_a_cancel_ends_the_unstarted_hosts_not_reached_and_lets_a_started_one_finish() raises:
    var rig = scheduled(batch_policy(2, 0), _hosts("h1", "h2", "h3"))
    assert_true(starts(rig, "h1"))
    assert_true(starts(rig, "h2"))
    _ = tell(rig, "h2", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED))
    since(rig, "h2", UNIX - 10_000)
    _ = rig.cancel(String(RUN), "not today")
    assert_equal(steps(rig)[0], "h1:staging")
    assert_equal(steps(rig)[1], "h2:not_reached")
    assert_equal(steps(rig)[2], "h3:not_reached")
    assert_false(Bool(ordered(rig, "h2", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED))))
    assert_false(starts(rig, "h3"))
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DRAINING))
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_true(turn_of(rig, "h1").step == Step.DONE)


# Proves (section 5.7, the row `halted`; section 5.4): a host whose daemon reports its turn halted has its step and reason stored and
# marks the run halted in its group: no further host of that group starts although its batch has a free place, while the run's other
# group goes on; `Get` names the halted group. And the halted host keeps its batch place: a host of another run of the group with a
# batch of 1, which no halt holds back, is not started while it is halted, and is once its turn has ended.
# Catches: a halt that stops every group of the run, one that stops none, a halt reason lost, and a halted host whose place is given
# to another host while it stays cordoned.
def test_a_halt_stops_new_hosts_in_its_group_only_and_keeps_its_place() raises:
    var rig = MaintRig()
    group_with(rig, String(GROUP), batch_policy(2, 0), _hosts("a1", "a2"))
    group_with(rig, "beta", batch_policy(1, 0), _hosts("b1", "b2"))
    var asked = hosts_request(ids("a1", "a2", "b1", "b2"))
    asked.take_last_host = True
    _ = rig.schedule(asked^)
    assert_true(starts(rig, "a1"))
    _ = tell(rig, "a1", report_at(String(ORDER), _S.MAINTENANCE_STEP_HALTED, "drain: exit 3"))
    var held = turn_of(rig, "a1")
    assert_true(held.step == Step.HALTED)
    assert_equal(held.reason, "drain: exit 3")
    assert_false(starts(rig, "a2"), "alpha is halted")
    assert_true(starts(rig, "b1"), "beta goes on")
    _ = tell(rig, "b1", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_true(starts(rig, "b2"))
    var run = rig.get(String(RUN)).run.value().copy()
    assert_equal(run.state.value, MaintenanceState.MAINTENANCE_STATE_HALTED)
    assert_equal(len(run.halted_groups), 1)
    assert_equal(run.halted_groups[0], String(GROUP))

    var other = run_of("run-2-1", List[RunHost]())
    other.hosts.append(waiting("a3", String(GROUP), of_kinds(Kind.LINUX)))
    other.take_last_host = True
    other.batch = Optional[UInt32](1)
    var more = List[Run]()
    more.append(other^)
    rig.seed_runs(more^)
    rig.member(String(GROUP), "a3")
    assert_false(Bool(ordered(rig, "a3", linux_report())), "a1 holds alpha's place")
    var edited = rig.runs()
    edited[0].hosts[0].step = Step.DONE
    rig.store_runs(edited^)
    assert_equal(ordered(rig, "a3", linux_report()).value(), "maintain-run-2-1")


# Proves (section 5.7, the row `not back`): a host whose turn is not back (silent past its group's `return_secs` while rebooting)
# halts its group and holds its place; when its daemon reports again, its step follows the report, the halt is lifted but its place is
# held while it is in its turn, and once it is done the next host starts.
# Catches: a host not back whose place is given away while it may still come back, and one whose return does not resume its turn.
def test_a_host_not_back_holds_its_place_until_its_report_moves_it_on() raises:
    var rig = scheduled(batch_policy(1, 0), _hosts("h1", "h2"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_REBOOTING))
    var held = rig.runs()
    held[0].hosts[0].step = Step.NOT_BACK
    rig.store_runs(held^)
    assert_false(starts(rig, "h2"), "halted, and the place is held")
    var groups = halted_groups(rig.runs()[0])
    assert_equal(len(groups), 1)
    assert_equal(groups[0], String(GROUP))
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_CHECKING))
    assert_true(turn_of(rig, "h1").step == Step.CHECKING)
    assert_equal(len(halted_groups(rig.runs()[0])), 0)
    assert_false(starts(rig, "h2"), "h1 is in its turn")
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_true(starts(rig, "h2"))


# Proves: a deferred host offered again `MAX_OFFERED_AGAIN` times is not offered again, its backoff passed; its run does not end while
# it is deferred, and `Cancel` ends it, the host not reached.
# Catches: an offer past the count whose order id would no longer fit the wire's 64 bytes.
def test_a_host_offered_again_as_often_as_an_order_id_allows_is_not_offered_more() raises:
    var rig = scheduled(batch_policy(1, 0), _hosts("h1"))
    var held = rig.runs()
    held[0].hosts[0].step = Step.DEFERRED
    held[0].hosts[0].offered_again = MAX_OFFERED_AGAIN
    rig.store_runs(held^)
    assert_false(starts(rig, "h1"))
    assert_true(turn_of(rig, "h1").step == Step.DEFERRED)
    assert_false(ended_at(rig.runs()[0], UNIX))
    _ = rig.cancel(String(RUN), "give up")
    assert_true(turn_of(rig, "h1").step == Step.NOT_REACHED)
    assert_true(ended_at(rig.runs()[0], UNIX))


# Proves: a start decided for a deferred host under an order id that is no longer its next one (another coordinator offered it again
# in between) stores nothing, sends nothing and writes no audit entry; the start under its next order id is stored.
# Catches: two offers of one deferred host counted, or sent under one order id.
def test_a_start_under_a_stale_order_id_stores_and_sends_nothing() raises:
    var rig = scheduled(batch_policy(1, 0), _hosts("h1"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED))
    var before = rig.runs()
    var audited = len(rig.audit())
    var id = HostId.parse("h1")
    ref core = rig.farm.world.rig.c.core
    var next = start_turn(core, id, plain_ordered(String(ORDER)), UNIX)
    assert_equal(next.kind, MaintainNext.BUSY)
    assert_true(same_runs(rig.runs(), before))
    assert_equal(len(rig.audit()), audited)
    next = start_turn(core, id, plain_ordered(String(ORDER_2)), UNIX)
    assert_equal(next.kind, MaintainNext.ORDER)
    assert_equal(turn_of(rig, "h1").offered_again, 1)
    before = rig.runs()
    audited = len(rig.audit())
    next = start_turn(core, id, plain_ordered(String(ORDER_2)), UNIX)
    assert_equal(next.kind, MaintainNext.BUSY, "h1 is in its turn already")
    assert_true(same_runs(rig.runs(), before))
    assert_equal(len(rig.audit()), audited)


# Proves: a bake count the store refuses leaves the count held and the place taken; once the store takes writes again, the next healthy
# heartbeat counts from what is held.
# Catches: a bake counted in memory only, which a restart would read as baked or not baked at random, and a refused write that frees
# the place.
def test_a_bake_count_that_cannot_be_stored_counts_again_at_the_next_beat() raises:
    var rig = _baking(1, 0, 1, _hosts("h1", "h2"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    rig.farm.world.rig.fake.refuse(store_failure())
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    rig.farm.world.rig.fake.heal()
    assert_equal(turn_of(rig, "h1").baked_beats, 0)
    assert_false(starts(rig, "h2"), "h1 still bakes")
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_equal(turn_of(rig, "h1").baked_beats, 1)
    assert_true(starts(rig, "h2"))


# Proves: a host in its turn when the run is cancelled, which then reports its turn deferred, is stored deferred, shown not reached
# since the cancel by `Get`, and never offered again.
# Catches: a cancelled run that lists a host deferred for ever.
def test_a_host_that_defers_after_a_cancel_is_shown_not_reached() raises:
    var rig = scheduled(batch_policy(1, 0), _hosts("h1"))
    assert_true(starts(rig, "h1"))
    _ = rig.cancel(String(RUN), "not today")
    _ = tell(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED, "stage: exit 75"))
    assert_true(turn_of(rig, "h1").step == Step.DEFERRED)
    since(rig, "h1", UNIX - 10_000)
    assert_false(
        Bool(ordered(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED, "stage: exit 75")))
    )
    var got = rig.get(String(RUN))
    assert_equal(got.hosts[0].step.value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_NOT_REACHED)
    assert_equal(got.hosts[0].since_unix, UNIX)
    assert_equal(got.hosts[0].reason, "stage: exit 75")


# Proves: a host done and baking in one run and in its turn of another holds one batch place, not two: with a batch of 2 the group's
# next host starts. While it is in that turn its heartbeats do not count toward the bake of the run it is done with, even healthy ones.
# Catches: one host counted twice against the batch, and a bake proven, or reset, by the heartbeats of a later turn.
def test_a_host_in_two_runs_holds_one_place_and_bakes_only_out_of_its_turn() raises:
    var rig = _baking(2, 0, 5, _hosts("h1", "h2", "h3"))
    var held = rig.runs()
    held[0].hosts[0].step = Step.DONE
    held[0].hosts[1].step = Step.DONE
    held[0].hosts[1].baked_beats = 5
    var other = run_of("run-2-1", List[RunHost]())
    var turn = waiting("h1", String(GROUP), of_kinds(Kind.LINUX))
    turn.step = Step.STAGING
    other.hosts.append(turn^)
    other.take_last_host = True
    held.append(other^)
    rig.store_runs(held^)
    assert_true(starts(rig, "h3"), "h1 holds one place of two")
    _ = tell(rig, "h1", linux_report())
    _ = tell(rig, "h1", linux_report())
    assert_equal(turn_of(rig, "h1").baked_beats, 0, "h1 is in a turn")
    held = rig.runs()
    held[1].hosts[0].step = Step.DONE
    rig.store_runs(held^)
    _ = tell(rig, "h1", linux_report())
    assert_equal(turn_of(rig, "h1").baked_beats, 1)
    assert_equal(rig.runs()[1].hosts[0].baked_beats, 1, "both bake")


# Proves: a deferred host still in its backoff holds back no host that waits: the next host of the group is started while it backs off.
# Catches: a deferred host that takes a free place, or blocks the order of hosts, before its backoff has passed.
def test_a_deferred_host_in_its_backoff_holds_back_no_waiting_host() raises:
    var rig = scheduled(batch_policy(1, 0), _hosts("h1", "h2"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", report_at(String(ORDER), _S.MAINTENANCE_STEP_DEFERRED))
    assert_true(starts(rig, "h2"), "h1 backs off: h2 is next")
    assert_true(turn_of(rig, "h1").step == Step.DEFERRED)


# Proves: a bake count decided on a run that, by the time it is stored, is no longer at the place it was read at (another change put a
# run before it) writes no count and no audit entry; the next heartbeat counts it.
# Catches: a count written to another run's host.
def test_a_bake_decided_on_a_run_that_moved_writes_nothing() raises:
    var rig = _baking(1, 0, 2, _hosts("h1", "h2"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    var audited = len(rig.audit())
    ref core = rig.farm.world.rig.c.core
    var read = core.ops.state().maintenance_runs.copy()
    var policies = group_policies(core)
    var need = SMap[UInt32]()
    for i in range(len(policies)):
        need.put(policies.key_at(i), policies.value_at(i).bake_beats)
    var id = HostId.parse("h1")
    var counts = baked(read, core.fleet_state().fleet.node(id), id, need, 0)
    assert_equal(len(counts), 1)
    var moved = rig.runs()
    moved.insert(0, run_of("run-1-1", List[RunHost]()))
    rig.store_runs(moved^)
    audited = len(rig.audit())
    store_bakes(core, id, read, counts, policies)
    var held = rig.runs()
    assert_equal(held[0].id, "run-1-1")
    assert_equal(held[1].hosts[0].baked_beats, 0)
    assert_equal(len(rig.audit()), audited)
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    assert_equal(rig.runs()[1].hosts[0].baked_beats, 1)


# Proves: a bake count decided on a turn that, by the time it is stored, has moved on (its step is no longer done, or the run no longer
# holds the host) writes nothing and audits nothing.
# Catches: a count written into a turn that was put back or retried in between, which would start its next bake at a stale number.
def test_a_bake_decided_on_a_turn_that_changed_writes_nothing() raises:
    var rig = _baking(1, 0, 2, _hosts("h1", "h2"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", at_step(_S.MAINTENANCE_STEP_DONE))
    ref core = rig.farm.world.rig.c.core
    var read = core.ops.state().maintenance_runs.copy()
    var policies = group_policies(core)
    var need = SMap[UInt32]()
    for i in range(len(policies)):
        need.put(policies.key_at(i), policies.value_at(i).bake_beats)
    var id = HostId.parse("h1")
    var counts = baked(read, core.fleet_state().fleet.node(id), id, need, 0)
    assert_equal(len(counts), 1)
    var edited = rig.runs()
    edited[0].hosts[0].step = Step.STAGING
    rig.store_runs(edited^)
    var held = rig.runs()
    var audited = len(rig.audit())
    store_bakes(core, id, read, counts, policies)
    assert_true(same_runs(rig.runs(), held))
    assert_equal(len(rig.audit()), audited)
    var emptied = rig.runs()
    emptied[0].hosts = List[RunHost]()
    rig.store_runs(emptied^)
    held = rig.runs()
    audited = len(rig.audit())
    store_bakes(core, id, read, counts, policies)
    assert_true(same_runs(rig.runs(), held))
    assert_equal(len(rig.audit()), audited)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
