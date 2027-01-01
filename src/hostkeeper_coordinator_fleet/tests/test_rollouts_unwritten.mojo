# =============================================================================
# test_rollouts_unwritten.mojo -- what `Rollouts.Advance`, `Pause` and `Resume` do when the audit or the store takes nothing.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-coordinator/src/rollouts_refusal_tests.rs about a change that cannot be written:
# an audit that takes no line (`Advance` and `Resume` are `audit_unavailable` and change nothing, `Pause` stands, written memory
# first) and a store that cannot be written (`store_failed`, nothing changed).
#
# Ported: advance_and_resume_refuse_when_the_audit_cannot_be_appended_but_pause_stands and
# advance_and_resume_refuse_store_failed_and_change_nothing_when_the_write_fails.
#
# Differences from the Rust: the audit file that fails with a full disk is the fake backend refusing the commits that carry an
# audit line (`refuse_lines`), and the ops file that cannot be written is the fake refusing the commits that carry an operations
# state (`refuse_ops`); the state a refusal must leave as it was is the operations state, the desired state and the audit lines.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.rollouts import PlanWait, RolloutsRefusal

from hostkeeper_coordinator_store.fake import audit_failure, store_failure

from hostkeeper_coordinator_fleet.testing import WEB
from hostkeeper_coordinator_fleet.testing_rollouts import (
    REASON,
    STAGES,
    advance,
    advance_refused,
    audit_actions,
    entry_is,
    farm_rig,
    gate_of,
    kept,
    pause,
    pause_refused,
    resume,
    resume_refused,
    Setup,
    ring_newest,
    snapshot,
)


# Proves: with the audit taking no lines, `Advance` and `Resume` are each refused `audit_unavailable` and change nothing (the state
# is as it was), while `Pause` stands, written memory first: the plan is paused, the ring holds its entry and the audit does not;
# once the audit takes lines again the same Resume and Advance are made, so the refusals were the audit's.
# Catches: an Advance or a Resume that applies its change and only logs the failed append, a Pause refused for its audit (the
# operator's way to stop a rollout on a full disk), or a refusal reported as `store_failed`.
def test_advance_and_resume_refuse_when_the_audit_cannot_be_appended_but_pause_stands() raises:
    """An Advance and a Resume are refused when the audit cannot be appended, but a Pause stands."""
    var s = farm_rig(String(STAGES))
    assert_equal(s.round(), "d1,d2")
    assert_equal(s.round(), "")
    s.rig.fake.refuse_lines(audit_failure())

    var before = snapshot(s.rig)
    assert_equal(advance_refused(s.rig), RolloutsRefusal.ROLLOUTS_REFUSAL_AUDIT_UNAVAILABLE)
    assert_true(snapshot(s.rig).same(before))
    assert_false(Bool(kept(s.rig)))

    var answer = pause(s.rig)
    assert_true(answer.plan.value().paused)
    var ringed = ring_newest(s.rig)
    assert_equal(ringed.action, "rollout_pause")
    assert_equal(ringed.by, "operator")
    assert_equal(ringed.reason.value(), REASON)
    assert_true(entry_is(answer.entry, ringed.seq, "rollout_pause", REASON))
    var logged = audit_actions(s.rig)
    for i in range(len(logged)):
        assert_true(logged[i] != "rollout_pause")
    assert_true(Bool(kept(s.rig).value().paused))

    var paused = snapshot(s.rig)
    assert_equal(resume_refused(s.rig), RolloutsRefusal.ROLLOUTS_REFUSAL_AUDIT_UNAVAILABLE)
    assert_true(snapshot(s.rig).same(paused))

    s.rig.fake.heal()
    _ = resume(s.rig)
    _ = advance(s.rig)
    var after = audit_actions(s.rig)
    assert_equal(after[len(after) - 1], "rollout_advance")
    assert_equal(after[len(after) - 2], "rollout_resume")


# Proves: with the store unwritable, `Advance` and `Resume` are each refused `store_failed` and the operations state in memory and in
# the backend are as they were (the plan is still waiting, the pause still stands); once the store can be written the same two calls
# are made, so the refusal was the store's.
# Catches: an Advance or a Resume that stands in memory after its write failed, or a failed write reported as `audit_unavailable`.
def test_advance_and_resume_refuse_store_failed_and_change_nothing_when_the_write_fails() raises:
    """An Advance and a Resume refuse store_failed and change nothing when the write fails."""
    var s = farm_rig(String(STAGES))
    assert_equal(s.round(), "d1,d2")
    assert_equal(s.round(), "")

    s.rig.fake.refuse_ops(store_failure())
    var before = snapshot(s.rig)
    assert_equal(advance_refused(s.rig), RolloutsRefusal.ROLLOUTS_REFUSAL_STORE_FAILED)
    assert_true(snapshot(s.rig).same(before))
    assert_false(Bool(kept(s.rig)))
    assert_equal(gate_of(s.rig, "d3"), "advance_wait")

    s.rig.fake.heal()
    _ = pause(s.rig)
    s.rig.fake.refuse_ops(store_failure())
    var paused = snapshot(s.rig)
    assert_equal(resume_refused(s.rig), RolloutsRefusal.ROLLOUTS_REFUSAL_STORE_FAILED)
    assert_true(snapshot(s.rig).same(paused))
    assert_true(Bool(kept(s.rig).value().paused))
    assert_equal(gate_of(s.rig, "d3"), "paused")

    s.rig.fake.heal()
    _ = resume(s.rig)
    _ = advance(s.rig)


# Proves: a Pause whose commit fails for the store (not its audit line) is refused `store_failed`, and stands in memory all the
# same: an operator's stop is not lost to a failed write, and the next heartbeat orders no host and holds each `paused`.
# Catches: a Pause that is dropped when the store cannot be written.
def test_a_pause_the_store_cannot_write_is_refused_and_stands() raises:
    """A Pause the store cannot write is refused and stands."""
    var s = farm_rig(String(STAGES))
    s.rig.fake.refuse_ops(store_failure())
    assert_equal(pause_refused(s.rig), RolloutsRefusal.ROLLOUTS_REFUSAL_STORE_FAILED)
    assert_true(Bool(kept(s.rig).value().paused))
    assert_equal(s.round(), "")
    assert_equal(gate_of(s.rig, "d1"), "paused")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
