# =============================================================================
# test_rollouts_refusals.mojo -- what `Rollouts.Advance`, `Pause` and `Resume` refuse before they look at the plan.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-coordinator/src/rollouts_refusal_tests.rs about who may call and what a call must
# name: a caller without the operator token, an unknown service, a bad reason, a service with no desired version, and a request that
# names a host group. Each refusal is exact and nothing changes.
#
# Ported: only_the_operator_token_may_advance_pause_or_resume, a_service_the_coordinator_does_not_manage_is_unknown_service,
# a_reason_that_is_empty_or_holds_a_control_character_is_invalid_request,
# a_reason_of_256_bytes_is_taken_whole_and_blanks_around_it_are_trimmed and
# advance_of_a_service_with_no_desired_state_is_no_desired. test_rollouts_not_waiting.mojo ports the refusals of a plan that does
# not wait, test_rollouts_unwritten.mojo the refusals of a store or an audit that takes nothing.
#
# Differences from the Rust: the state a refused call must leave as it was is the operations state in memory and in the backend,
# the desired state and the audit lines, where the Rust compares the bytes of four files. The request that names a host group is
# new: the Rust reaches it in group_calls_tests.rs.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.rollouts import AdvanceRequest, PauseRequest, ResumeRequest, RolloutsRefusal

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.rollouts_calls import RolloutsRefused, rollout_advance, rollout_pause, rollout_resume
from hostkeeper_coordinator_fleet.testing import WEB, web_rig
from hostkeeper_coordinator_fleet.testing_calls import caller
from hostkeeper_coordinator_fleet.testing_rollouts import (
    REASON,
    STAGES,
    advance,
    advance_refusal,
    advance_refused,
    kept,
    pause,
    pause_as,
    pause_refusal,
    resume,
    resume_as,
    resume_refusal,
    snapshot,
    waiting_rig,
)

comptime _R = RolloutsRefusal


# Proves: with no token `Rollouts.Advance`, `Pause` and `Resume` are each refused `unauthorized`, and with a valid CI token
# `forbidden`, whatever the service and the reason say (the caller is judged before the service and the reason), and the state is as
# it was; the operator's token, on the same state, advances.
# Catches: a call that reads the service or the reason before the caller, or a CI token that reaches a plan.
def test_only_the_operator_token_may_advance_pause_or_resume() raises:
    """Only the operator token may advance, pause or resume."""
    var s = waiting_rig()
    var before = snapshot(s.rig)
    var services = List[String]()
    services.append(String(WEB))
    services.append(String("nosuch"))
    services.append(String(WEB))
    var reasons = List[String]()
    reasons.append(String(REASON))
    reasons.append(String(""))
    reasons.append(String(""))
    for i in range(3):
        assert_equal(advance_refusal(s.rig, Caller.anonymous(), services[i], reasons[i]), _R.ROLLOUTS_REFUSAL_UNAUTHORIZED)
        assert_equal(pause_refusal(s.rig, Caller.anonymous(), services[i], reasons[i]), _R.ROLLOUTS_REFUSAL_UNAUTHORIZED)
        assert_equal(resume_refusal(s.rig, Caller.anonymous(), services[i], reasons[i]), _R.ROLLOUTS_REFUSAL_UNAUTHORIZED)
        assert_equal(advance_refusal(s.rig, Caller.ci(), services[i], reasons[i]), _R.ROLLOUTS_REFUSAL_FORBIDDEN)
        assert_equal(pause_refusal(s.rig, Caller.ci(), services[i], reasons[i]), _R.ROLLOUTS_REFUSAL_FORBIDDEN)
        assert_equal(resume_refusal(s.rig, Caller.ci(), services[i], reasons[i]), _R.ROLLOUTS_REFUSAL_FORBIDDEN)
    assert_true(snapshot(s.rig).same(before))
    _ = advance(s.rig)


# Proves: a service the coordinator does not manage is `unknown_service` for all three calls, even with a reason that is empty (the
# service is judged before the reason), and nothing changes.
def test_a_service_the_coordinator_does_not_manage_is_unknown_service() raises:
    """A service the coordinator does not manage is unknown_service."""
    var s = waiting_rig()
    var before = snapshot(s.rig)
    var reasons = List[String]()
    reasons.append(String(REASON))
    reasons.append(String(""))
    for i in range(2):
        assert_equal(advance_refusal(s.rig, caller(), String("nosuch"), reasons[i]), _R.ROLLOUTS_REFUSAL_UNKNOWN_SERVICE)
        assert_equal(pause_refusal(s.rig, caller(), String("nosuch"), reasons[i]), _R.ROLLOUTS_REFUSAL_UNKNOWN_SERVICE)
        assert_equal(resume_refusal(s.rig, caller(), String("nosuch"), reasons[i]), _R.ROLLOUTS_REFUSAL_UNKNOWN_SERVICE)
    assert_true(snapshot(s.rig).same(before))


# Proves: a reason that is empty, only blanks, holds a control character (a new line, a tab, a bell, a NUL) or is 257 bytes is
# `invalid_request` for all three calls and changes nothing; it is judged before the service has a desired version (an Advance of
# `db`, which has none, is `invalid_request` and not `no_desired`).
# Catches: a reason taken unchecked into the audit log.
def test_a_reason_that_is_empty_or_holds_a_control_character_is_invalid_request() raises:
    """A reason that is empty or holds a control character is invalid_request."""
    var s = waiting_rig()
    var before = snapshot(s.rig)
    var reasons = List[String]()
    reasons.append(String(""))
    reasons.append(String("   "))
    reasons.append(String("two\nlines"))
    reasons.append(String("a\ttab"))
    reasons.append(String("bell\x07"))
    reasons.append(String("nul\x00"))
    reasons.append(String("x") * 257)
    for i in range(len(reasons)):
        assert_equal(advance_refusal(s.rig, caller(), String(WEB), reasons[i]), _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
        assert_equal(pause_refusal(s.rig, caller(), String(WEB), reasons[i]), _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
        assert_equal(resume_refusal(s.rig, caller(), String(WEB), reasons[i]), _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    assert_equal(advance_refusal(s.rig, caller(), String("db"), String("")), _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    assert_true(snapshot(s.rig).same(before))


# Proves: a reason of exactly 256 bytes is taken, and the audit entry carries it whole; the reason is trimmed of the blanks around
# it.
def test_a_reason_of_256_bytes_is_taken_whole_and_blanks_around_it_are_trimmed() raises:
    """A reason of 256 bytes is taken whole and blanks around it are trimmed."""
    var s = waiting_rig()
    var long = String("y") * 256
    var paused = pause_as(s.rig, caller(), String(WEB), String("  ", long, "  "))
    assert_equal(paused.entry.value().reason.value(), long)
    var resumed = resume_as(s.rig, caller(), String(WEB), String("\tdone\t"))
    assert_equal(resumed.entry.value().reason.value(), "done")


# Proves: a service with no desired version has no plan to advance: `no_desired`, nothing changes; its plan can still be paused and
# resumed (the pause belongs to the service), and the answers carry no plan.
def test_advance_of_a_service_with_no_desired_state_is_no_desired() raises:
    """An Advance of a service with no desired state is no_desired."""
    var rig = web_rig(String(STAGES))
    var before = snapshot(rig)
    assert_equal(advance_refused(rig), _R.ROLLOUTS_REFUSAL_NO_DESIRED)
    assert_true(snapshot(rig).same(before))

    var paused = pause(rig)
    assert_false(Bool(paused.plan))
    var held = kept(rig).value().copy()
    assert_equal(held.paused.value().by, "operator")
    assert_equal(held.paused.value().reason, REASON)
    assert_false(Bool(held.version))
    assert_equal(advance_refused(rig), _R.ROLLOUTS_REFUSAL_NO_DESIRED)
    var resumed = resume(rig)
    assert_false(Bool(resumed.plan))
    assert_false(Bool(kept(rig)))


# Proves: a pause, a resume and an advance of a plan that waits for an operator are each accepted (no refusal number), and a
# refusal is written by its number.
# Catches: a call helper that reads an accepted call as a refusal, or a refusal that is written without its number.
def test_a_call_the_plan_accepts_has_no_refusal() raises:
    """A call the plan accepts has no refusal."""
    var s = waiting_rig()
    assert_equal(pause_refusal(s.rig, caller(), String(WEB), String(REASON)), -1)
    assert_equal(resume_refusal(s.rig, caller(), String(WEB), String(REASON)), -1)
    assert_equal(advance_refusal(s.rig, caller(), String(WEB), String(REASON)), -1)
    assert_equal(String(RolloutsRefused(_R.ROLLOUTS_REFUSAL_NOT_WAITING)), "rollouts refusal 6")


# Proves: a request that names a host group is refused `not_in_host_group` by a coordinator that holds none, for all three calls,
# after the caller is judged and before the service is, and nothing changes.
# Catches: a group named to a coordinator without groups taken as if it named none.
def test_a_request_that_names_a_host_group_is_refused_where_there_are_none() raises:
    """A request that names a host group is refused where there are none."""
    var s = waiting_rig()
    var before = snapshot(s.rig)
    var seams = s.rig.seams.copy()
    var numbers = List[Int]()
    try:
        _ = rollout_advance(s.rig.core, seams, caller(), AdvanceRequest(String(WEB), String(REASON), String("alpha")))
    except why:
        numbers.append(why.refusal.value)
    try:
        _ = rollout_pause(s.rig.core, seams, caller(), PauseRequest(String("nosuch"), String(""), String("alpha")))
    except why:
        numbers.append(why.refusal.value)
    try:
        _ = rollout_resume(s.rig.core, seams, caller(), ResumeRequest(String(WEB), String(REASON), String("alpha")))
    except why:
        numbers.append(why.refusal.value)
    assert_equal(len(numbers), 3)
    for i in range(3):
        assert_equal(numbers[i], _R.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP)
    assert_true(snapshot(s.rig).same(before))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
