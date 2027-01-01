# =============================================================================
# test_rollouts_calls.mojo -- the operator's `Rollouts.Advance`, `Rollouts.Pause` and `Rollouts.Resume` when they act.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/rollouts_calls_tests.rs, over a coordinator answering the heartbeats of eight
# daemons (testing_rollouts.mojo): the audit entry each call writes, what the plan and the hosts' next heartbeats show after, and
# what a pause stands across. What the calls refuse is test_rollouts_refusals.mojo's, test_rollouts_not_waiting.mojo's and
# test_rollouts_unwritten.mojo's.
#
# Ported: advance_enters_a_manual_stage_after_a_done_one, advance_enters_a_manual_first_stage_before_any_host_is_ordered,
# pause_tells_hosts_not_started_paused_and_lets_a_running_update_finish, a_second_pause_is_already_paused_and_changes_nothing,
# resume_lets_the_plan_go_on, resume_of_a_plan_that_is_not_paused_is_not_paused, a_pause_stands_across_a_new_desired_version,
# resume_leaves_no_empty_record, resume_keeps_the_position_the_pause_stood_over and
# each_call_is_one_line_of_the_audit_file_in_the_order_made.
#
# Differences from the Rust: the Rust reads the files of a scratch directory; the entries are read from the ops store's ring and
# the backend's audit lines, and a state that must be as it was is the operations state, in memory and in the backend, the desired
# state and the number of audit lines. The halts file's JSON of a position (`resume_leaves_no_empty_record`,
# `resume_keeps_the_position_the_pause_stood_over` read it) is the store's format and is asserted by the store's tests; here the
# position is read from the operations state.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.rollouts import PlanWait, RolloutsRefusal

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.testing import WEB
from hostkeeper_coordinator_fleet.testing_calls import caller, set_web
from hostkeeper_coordinator_fleet.testing_rollouts import (
    MANUAL_FIRST,
    REASON,
    STAGES,
    advance,
    advance_refused,
    all_in,
    audit_actions,
    done_hosts,
    entry_is,
    farm_rig,
    gate_of,
    kept,
    last_seq,
    pause,
    pause_as,
    pause_refusal,
    pause_refused,
    resume,
    resume_as,
    resume_refused,
    ring_newest,
    sizes,
    snapshot,
    stage_hosts,
    update_to,
    waiting_rig,
)


# Proves: a done first stage before a manual second one waits: no host of the second stage is ordered and each is told
# `advance_wait`; `Advance` then enters stage 2: the audit entry is `rollout_advance` by the operator's token name, its reason names
# the service, the version and "stage 2 of 3 (4 hosts)" and then the operator's reason; the answer's entry is the ring's newest
# and the backend holds it too, and its plan is at stage 2 of sizes 2, 4 and 8, with the first stage's hosts done and nothing to
# wait for; the position kept is stage 2 with the two done hosts; the next heartbeats order the two hosts the stage adds, and no
# more; a second Advance is `not_waiting`.
# Catches: a manual stage entered with no audit line, an entry under the coordinator's name, a reason that does not say which stage
# was entered, or an Advance that does not let the stage's hosts be ordered.
def test_advance_enters_a_manual_stage_after_a_done_one() raises:
    """An Advance enters a manual stage after a done one."""
    var s = waiting_rig()
    for i in range(2, 8):
        assert_equal(gate_of(s.rig, String("d", i + 1)), "advance_wait")
    var seq = last_seq(s.rig)

    var answer = advance(s.rig)

    var reason = String("web 2.0: stage 2 of 3 (4 hosts): ", REASON)
    assert_true(entry_is(answer.entry, seq + 1, "rollout_advance", reason))
    var written = ring_newest(s.rig)
    assert_equal(written.seq, seq + 1)
    assert_equal(written.by, "operator")
    assert_equal(written.action, "rollout_advance")
    assert_equal(written.service.value(), "web")
    assert_equal(written.reason.value(), reason)
    var lines = s.rig.fake.audit()
    assert_equal(lines[len(lines) - 1].seq, written.seq)
    assert_equal(lines[len(lines) - 1].action, "rollout_advance")

    var plan = answer.plan.value().copy()
    assert_equal(plan.version, "2.0")
    assert_equal(plan.current, UInt32(2))
    assert_equal(plan.eligible, UInt32(8))
    assert_equal(sizes(plan), "2,4,8")
    assert_equal(plan.waiting.value, PlanWait.PLAN_WAIT_NONE)
    assert_false(plan.paused)
    assert_false(plan.finished)
    assert_equal(stage_hosts(plan, 1), all_in("d1,d2", "done"))
    assert_equal(stage_hosts(plan, 2), all_in("d3,d4", "waiting"))
    var position = kept(s.rig).value().copy()
    assert_equal(position.version.value(), version("2.0"))
    assert_equal(position.entered, UInt32(2))
    assert_equal(done_hosts(position), "d1,d2")
    assert_false(Bool(position.paused))

    assert_true(s.farm.beat(s.rig, 2) == update_to("2.0"))
    assert_true(s.farm.beat(s.rig, 3) == update_to("2.0"))
    assert_true(not s.farm.beat(s.rig, 4).is_update())
    assert_equal(gate_of(s.rig, "d5"), "stage_wait")
    assert_equal(advance_refused(s.rig), RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_WAITING)


# Proves: a plan whose first stage is manual orders no host at all before the Advance (every host is told `advance_wait`, and
# nothing is kept); the Advance enters stage 1 of 2 ("web 2.0: stage 1 of 2 (4 hosts): " and the operator's reason), the plan
# answers `current` 1 with no host ordered yet, and the next heartbeats order the stage's four hosts, two at a time under the
# daemon role's `max_updating`, and no host of the second stage.
# Catches: a first manual stage that starts by itself, or an Advance of a plan that has not entered any stage that is refused.
def test_advance_enters_a_manual_first_stage_before_any_host_is_ordered() raises:
    """An Advance enters a manual first stage before any host is ordered."""
    var s = farm_rig(String(MANUAL_FIRST))
    assert_equal(s.round(), "")
    for i in range(8):
        assert_equal(gate_of(s.rig, String("d", i + 1)), "advance_wait")
    assert_false(Bool(kept(s.rig)))
    var seq = last_seq(s.rig)

    var answer = advance(s.rig)

    var reason = String("web 2.0: stage 1 of 2 (4 hosts): ", REASON)
    assert_true(entry_is(answer.entry, seq + 1, "rollout_advance", reason))
    var plan = answer.plan.value().copy()
    assert_equal(plan.current, UInt32(1))
    assert_equal(sizes(plan), "4,8")
    assert_equal(plan.waiting.value, PlanWait.PLAN_WAIT_NONE)
    assert_equal(stage_hosts(plan, 1), all_in("d1,d2,d3,d4", "waiting"))
    var position = kept(s.rig).value().copy()
    assert_equal(position.version.value(), version("2.0"))
    assert_equal(position.entered, UInt32(1))
    assert_equal(done_hosts(position), "")
    assert_false(Bool(position.paused))

    assert_equal(s.round(), "d1,d2")
    assert_equal(s.round(), "d3,d4")
    assert_equal(s.round(), "d5,d6")
    assert_equal(s.farm.count("2.0"), 6)


# Proves: `Pause` in the middle of the first stage writes `rollout_pause` by the operator's token with the operator's reason as it
# stands; the answer's plan is paused, by `operator`, with the reason, waiting `paused`, and shows the two ordered hosts updating;
# every host that has not started is told `paused`; the two running updates finish (both hosts run 2.0 at their next heartbeat and
# are not ordered anything) and `Resume` shows them done; no other host is ordered while it is paused.
# Catches: a pause that undoes or blocks an update already ordered, a host not started that is still ordered, or a pause whose
# answer omits who paused and why.
def test_pause_tells_hosts_not_started_paused_and_lets_a_running_update_finish() raises:
    """A Pause tells the hosts not started `paused` and lets a running update finish."""
    var s = farm_rig(String(STAGES))
    assert_equal(s.round(), "d1,d2")
    var seq = last_seq(s.rig)

    var answer = pause(s.rig)

    assert_true(entry_is(answer.entry, seq + 1, "rollout_pause", REASON))
    var written = ring_newest(s.rig)
    assert_equal(written.seq, seq + 1)
    assert_equal(written.by, "operator")
    assert_equal(written.action, "rollout_pause")
    assert_equal(written.reason.value(), REASON)
    var plan = answer.plan.value().copy()
    assert_true(plan.paused)
    assert_equal(plan.paused_by.value(), "operator")
    assert_equal(plan.pause_reason.value(), REASON)
    assert_equal(plan.waiting.value, PlanWait.PLAN_WAIT_PAUSED)
    assert_equal(plan.current, UInt32(1))
    assert_equal(stage_hosts(plan, 1), all_in("d1,d2", "updating"))
    for i in range(2, 8):
        assert_equal(gate_of(s.rig, String("d", i + 1)), "paused")

    assert_equal(s.round(), "")
    assert_equal(s.round(), "")
    assert_equal(s.farm.running[0], "2.0")
    assert_equal(s.farm.running[1], "2.0")
    assert_equal(s.farm.count("2.0"), 2)
    for i in range(2, 8):
        assert_equal(gate_of(s.rig, String("d", i + 1)), "paused")

    var resumed = resume(s.rig)
    assert_equal(stage_hosts(resumed.plan.value(), 1), all_in("d1,d2", "done"))


# Proves: a second `Pause` is `already_paused`, nothing is written (the operations state, the desired state and the audit lines are as
# they were) and the first pause's operator and reason stand.
def test_a_second_pause_is_already_paused_and_changes_nothing() raises:
    """A second Pause is already_paused and changes nothing."""
    var s = waiting_rig()
    _ = pause(s.rig)
    var before = snapshot(s.rig)
    var ring = len(s.rig.core.ops.state().audit)
    assert_equal(
        pause_refusal(s.rig, caller(), String(WEB), "again, for another reason"),
        RolloutsRefusal.ROLLOUTS_REFUSAL_ALREADY_PAUSED,
    )
    assert_true(snapshot(s.rig).same(before))
    assert_equal(len(s.rig.core.ops.state().audit), ring)
    var pause_kept = kept(s.rig).value().paused.value().copy()
    assert_equal(pause_kept.by, "operator")
    assert_equal(pause_kept.reason, REASON)


# Proves: `Resume` writes `rollout_resume` by the operator's token with the operator's reason; the answer's plan is not paused (no
# operator, no reason) and goes on from where it stood: with the default plan paused before any host started, nobody is ordered
# while paused, and after the Resume the first host to ask is ordered the first stage.
def test_resume_lets_the_plan_go_on() raises:
    """A Resume lets the plan go on."""
    var s = farm_rig(String())
    _ = pause(s.rig)
    assert_equal(s.round(), "")
    var seq = last_seq(s.rig)

    var answer = resume_as(s.rig, caller(), String(WEB), "all clear")

    assert_true(entry_is(answer.entry, seq + 1, "rollout_resume", "all clear"))
    assert_equal(ring_newest(s.rig).action, "rollout_resume")
    var plan = answer.plan.value().copy()
    assert_false(plan.paused)
    assert_false(Bool(plan.paused_by))
    assert_false(Bool(plan.pause_reason))
    assert_equal(plan.waiting.value, PlanWait.PLAN_WAIT_NONE)
    assert_equal(sizes(plan), "1,4,8")
    assert_equal(plan.current, UInt32(1))

    assert_equal(s.round(), "d1")


# Proves: `Resume` of a plan that is not paused is `not_paused`, before any pause and after one is lifted, and nothing is written.
def test_resume_of_a_plan_that_is_not_paused_is_not_paused() raises:
    """A Resume of a plan that is not paused is not_paused."""
    var s = waiting_rig()
    var before = snapshot(s.rig)
    assert_equal(resume_refused(s.rig), RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_PAUSED)
    assert_true(snapshot(s.rig).same(before))
    _ = pause(s.rig)
    _ = resume(s.rig)
    var after = snapshot(s.rig)
    assert_equal(resume_refused(s.rig), RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_PAUSED)
    assert_true(snapshot(s.rig).same(after))


# Proves: a pause belongs to the service, not to a version: after CI sets 3.0 the plan is still paused (the position kept still
# holds the pause, and every host is told `paused`), nobody is ordered 3.0, and after `Resume` the answer's plan is for 3.0 and
# starts at its first stage.
# Catches: a pause dropped by a new desired version, which would let a service an operator stopped roll on.
def test_a_pause_stands_across_a_new_desired_version() raises:
    """A pause stands across a new desired version."""
    var s = waiting_rig()
    _ = pause(s.rig)
    set_web(s.rig, "3.0", 3)

    var pause_kept = kept(s.rig).value().paused.value().copy()
    assert_equal(pause_kept.by, "operator")
    assert_equal(pause_kept.reason, REASON)
    for i in range(8):
        assert_equal(gate_of(s.rig, String("d", i + 1)), "paused")
    assert_equal(s.round(), "")

    var resumed = resume(s.rig)
    var plan = resumed.plan.value().copy()
    assert_equal(plan.version, "3.0")
    assert_false(plan.paused)
    assert_equal(plan.current, UInt32(1))
    assert_equal(s.round(), "d1,d2")
    assert_equal(s.farm.running[0], "3.0")


# Proves: `Resume` leaves no empty record: after a `Pause` and a `Resume` on a service whose plan kept nothing else, the position
# is gone from the operations state (while the pause was in force it held exactly the pause).
# Catches: a resume that leaves an empty position for the service.
def test_resume_leaves_no_empty_record() raises:
    """A Resume leaves no empty record."""
    var s = farm_rig(String(STAGES))
    _ = pause(s.rig)
    var held = kept(s.rig).value().copy()
    assert_true(Bool(held.paused))
    assert_false(Bool(held.version))
    assert_equal(held.entered, UInt32(0))
    assert_equal(len(held.done), 0)
    _ = resume(s.rig)
    assert_false(Bool(kept(s.rig)))
    assert_true(s.rig.core.ops.state().rollouts.is_empty())


# Proves: `Resume` removes only the pause: the position the plan had entered (stage 2, the two hosts done) is as `Advance` wrote it,
# in the operations state and in the backend.
def test_resume_keeps_the_position_the_pause_stood_over() raises:
    """A Resume keeps the position the pause stood over."""
    var s = waiting_rig()
    _ = advance(s.rig)
    var position = kept(s.rig).value().copy()
    assert_equal(position.entered, UInt32(2))
    assert_equal(done_hosts(position), "d1,d2")
    _ = pause(s.rig)
    assert_equal(kept(s.rig).value().paused.value().by, "operator")
    _ = resume(s.rig)
    assert_true(kept(s.rig).value() == position)
    assert_true(s.rig.fake.ops().rollouts.get(String(WEB)).value() == position)


# Proves: a Pause, a Resume and an Advance are each one line of the audit file, numbered one after the other in the order made, by
# the operator's token name, and the answers carry those numbers.
def test_each_call_is_one_line_of_the_audit_file_in_the_order_made() raises:
    """Each call is one line of the audit file in the order made."""
    var s = waiting_rig()
    var first = pause(s.rig)
    var second = resume(s.rig)
    var third = advance(s.rig)
    var lines = s.rig.fake.audit()
    var seq = first.entry.value().seq
    var n = len(lines)
    assert_equal(lines[n - 3].seq, seq)
    assert_equal(lines[n - 3].by, "operator")
    assert_equal(lines[n - 3].action, "rollout_pause")
    assert_equal(lines[n - 2].seq, seq + 1)
    assert_equal(lines[n - 2].by, "operator")
    assert_equal(lines[n - 2].action, "rollout_resume")
    assert_equal(lines[n - 1].seq, seq + 2)
    assert_equal(lines[n - 1].by, "operator")
    assert_equal(lines[n - 1].action, "rollout_advance")
    assert_equal(second.entry.value().seq, seq + 1)
    assert_equal(third.entry.value().seq, seq + 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
