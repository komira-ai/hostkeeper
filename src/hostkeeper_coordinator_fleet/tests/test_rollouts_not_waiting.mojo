# =============================================================================
# test_rollouts_not_waiting.mojo -- when `Rollouts.Advance` finds a plan that does not wait for an operator.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-coordinator/src/rollouts_refusal_tests.rs about an Advance of a plan that is not at a
# manual stage: each answer is `not_waiting` and writes nothing, and the same Advance enters the stage once what held it is gone.
#
# Ported: advance_while_the_stage_is_not_done_is_not_waiting, advance_when_the_next_stage_is_auto_is_not_waiting,
# advance_after_the_last_manual_stage_is_not_waiting, advance_while_paused_is_not_waiting, advance_while_halted_is_not_waiting,
# advance_while_the_version_is_marked_bad_is_not_waiting, advance_within_the_quiet_start_is_not_waiting and
# advance_when_every_host_has_rolled_is_not_waiting.
#
# Differences from the Rust: the operator's `Releases.Halt`, `Releases.MarkBad`, `Releases.UnmarkBad` and the JSON route's
# `clear_halt` are calls of the groups package, so the halt is raised and cleared by the change they make
# (`raise_by_operator`, `clear_halt_as_operator`), and the mark is written to the operations state; the state a refused call must
# leave as it was is the operations state, the desired state and the audit lines, not four files.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.rollouts import RolloutsRefusal

from hostkeeper_coordinator_fleet.testing import WEB
from hostkeeper_coordinator_fleet.testing_calls import clear_halt_as_operator
from hostkeeper_coordinator_fleet.testing_rollouts import (
    MANUAL_FIRST,
    STAGES,
    advance,
    advance_refused,
    farm_rig,
    halt_by_operator,
    halt_by_report,
    kept,
    mark_bad,
    pause,
    resume,
    snapshot,
    unmark_bad,
    waiting_rig,
)

comptime NOT_WAITING = RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_WAITING


# Proves: while the stage is not done (its hosts are ordered, then updating, and the first stage's bake not over) `Advance` is
# `not_waiting`, and the state and the audit lines are as they were; the plan keeps no position.
# Catches: an Advance that enters a manual stage before the stage before it is done.
def test_advance_while_the_stage_is_not_done_is_not_waiting() raises:
    """An Advance while the stage is not done is not_waiting."""
    var s = farm_rig(String(STAGES))
    assert_equal(advance_refused(s.rig), NOT_WAITING)
    assert_equal(s.round(), "d1,d2")
    var before = snapshot(s.rig)
    assert_equal(advance_refused(s.rig), NOT_WAITING)
    assert_true(snapshot(s.rig).same(before))
    assert_false(Bool(kept(s.rig)))

    assert_equal(s.round(), "")
    _ = advance(s.rig)


# Proves: when the stage after a done one enters by itself (the default plan, 1, 4 and 8 hosts), `Advance` is `not_waiting`, before
# and after the first stage is done, and nothing is written by it.
# Catches: an Advance that skips a stage an `auto` plan enters by itself.
def test_advance_when_the_next_stage_is_auto_is_not_waiting() raises:
    """An Advance when the next stage is auto is not_waiting."""
    var s = farm_rig(String())
    assert_equal(s.round(), "d1")
    assert_equal(advance_refused(s.rig), NOT_WAITING)
    assert_equal(s.round(), "d2,d3")
    var before = snapshot(s.rig)
    assert_equal(advance_refused(s.rig), NOT_WAITING)
    assert_true(snapshot(s.rig).same(before))


# Proves: with the second stage entered and the third (automatic) one not yet, `Advance` is `not_waiting`: the plan does not wait
# for an operator at an automatic stage.
def test_advance_after_the_last_manual_stage_is_not_waiting() raises:
    """An Advance after the last manual stage is not_waiting."""
    var s = waiting_rig()
    _ = advance(s.rig)
    assert_equal(s.round(), "d3,d4")
    assert_equal(advance_refused(s.rig), NOT_WAITING)
    _ = s.round()
    _ = s.round()
    assert_equal(advance_refused(s.rig), NOT_WAITING)


# Proves: while an operator has paused the plan, `Advance` is `not_waiting` though the stage is done and the next waits for it, and
# writes nothing; after `Resume` the same Advance enters the stage.
def test_advance_while_paused_is_not_waiting() raises:
    """An Advance while paused is not_waiting."""
    var s = waiting_rig()
    _ = pause(s.rig)
    var before = snapshot(s.rig)
    assert_equal(advance_refused(s.rig), NOT_WAITING)
    assert_true(snapshot(s.rig).same(before))
    _ = resume(s.rig)
    _ = advance(s.rig)


# Proves: while the service is halted by an operator, and while it is halted by a host's halt report, `Advance` is `not_waiting` and
# nothing is written by it; once an operator clears the halt the Advance enters the stage.
def test_advance_while_halted_is_not_waiting() raises:
    """An Advance while halted is not_waiting."""
    var s = waiting_rig()
    halt_by_operator(s.rig, "hold everything")
    var before = snapshot(s.rig)
    assert_equal(advance_refused(s.rig), NOT_WAITING)
    assert_true(snapshot(s.rig).same(before))
    _ = clear_halt_as_operator(s.rig, String(WEB), "checked")
    _ = advance(s.rig)

    var reported = waiting_rig()
    halt_by_report(reported.rig, "d3")
    assert_equal(reported.rig.core.ops.marks(String(WEB)).halt.value().node_id, "d3")
    _ = reported.round()
    var held = snapshot(reported.rig)
    assert_equal(advance_refused(reported.rig), NOT_WAITING)
    assert_true(snapshot(reported.rig).same(held))


# Proves: while the desired version is marked bad, `Advance` is `not_waiting` and writes nothing; once the mark is lifted the
# Advance enters the stage.
def test_advance_while_the_version_is_marked_bad_is_not_waiting() raises:
    """An Advance while the version is marked bad is not_waiting."""
    var s = waiting_rig()
    mark_bad(s.rig, "2.0")
    var before = snapshot(s.rig)
    assert_equal(advance_refused(s.rig), NOT_WAITING)
    assert_true(snapshot(s.rig).same(before))
    unmark_bad(s.rig)
    _ = advance(s.rig)


# Proves: within the coordinator's quiet start after a restart, `Advance` is `not_waiting` and writes nothing though the hosts it
# heard say the stage is done; once the quiet start is over (the clock 31 seconds on, the hosts still live) the same Advance enters
# the stage.
def test_advance_within_the_quiet_start_is_not_waiting() raises:
    """An Advance within the quiet start is not_waiting."""
    var s = waiting_rig()
    s.rig.restart()
    _ = s.round()
    var before = snapshot(s.rig)
    assert_equal(advance_refused(s.rig), NOT_WAITING)
    assert_true(snapshot(s.rig).same(before))
    s.rig.at(2031)
    var answer = advance(s.rig)
    assert_equal(answer.plan.value().current, UInt32(2))


# Proves: once every host runs the version and has baked, `Advance` is `not_waiting`: there is no stage left to enter.
def test_advance_when_every_host_has_rolled_is_not_waiting() raises:
    """An Advance when every host has rolled is not_waiting."""
    var s = waiting_rig()
    _ = advance(s.rig)
    s.farm.finish(s.rig, "2.0", 12)
    var before = snapshot(s.rig)
    assert_equal(advance_refused(s.rig), NOT_WAITING)
    assert_true(snapshot(s.rig).same(before))


# Proves: the first stage of a plan that is manual is not waiting for an Advance while a halt stands: the same refusal, and the
# Advance after the halt is cleared enters stage 1.
def test_advance_of_a_manual_first_stage_is_not_waiting_while_halted() raises:
    """An Advance of a manual first stage is not_waiting while halted."""
    var s = farm_rig(String(MANUAL_FIRST))
    halt_by_operator(s.rig, "hold everything")
    assert_equal(advance_refused(s.rig), NOT_WAITING)
    _ = clear_halt_as_operator(s.rig, String(WEB), "checked")
    var answer = advance(s.rig)
    assert_equal(answer.plan.value().current, UInt32(1))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
