# =============================================================================
# test_failed_hosts.mojo -- the failures a host can clear by itself, the streak of a deferral's reason, the wait of the
# n-th failure, and a plan that entered no stage.
# =============================================================================
#
# The port of the pure tests of crates/hostkeeper-coordinator/src/failed_hosts_tests.rs. A Rust test is portable when it
# reaches only the decision, stages, live, queue, failed_hosts and the fleet model; the others run a `Farm`
# (group_decision_support.rs: a coordinator over an enrollment, its ops store, its alert list and a clock, driven by
# heartbeats) or the retry of a fleet, and are not ported:
#
#   - a_failed_host_counts_as_done_failed_and_the_rest_of_the_group_is_ordered: heartbeats through the coordinator, its
#     `Alerts.List` and `plan_proto`.
#   - under_stop_a_failed_host_holds_its_stage: heartbeats through the coordinator and `plan_proto`.
#   - failed_hosts_that_reach_the_ceiling_stop_the_plan: heartbeats through the coordinator and `plan_proto`.
#   - failures_the_host_can_clear_count_for_no_ceiling: heartbeats through the coordinator.
#   - a_failed_host_that_is_not_healthy_holds_no_slot_of_a_plan_that_goes_on: heartbeats through the coordinator.
#   - a_failure_the_host_can_clear_is_ordered_again_after_the_backoff: typed orders through the coordinator, its clock
#     and its alert list (and the retry of a fleet, below).
#   - only_a_failure_the_host_can_clear_is_retried: typed orders through the coordinator and its clock.
#   - a_deferral_that_repeats_its_reason_is_an_alert_and_holds_nobody_else: typed orders through the coordinator, its
#     clock and its alert list.
#   - a_run_of_failures_counts_each_failure_once_and_ends_at_another_report: `Fleet::retry_by_itself`,
#     `failures_in_a_row`, `failing` and `set_aside` (fleet_retry.rs), which are not in this package.
#   - a_ceiling_counts_only_the_failures_the_host_cannot_clear: heartbeats through the coordinator.
#   - a_canary_holds_the_plan_only_while_it_is_the_current_stage: heartbeats through the coordinator and its clock.
#   - under_stop_a_failure_the_host_can_clear_holds_its_stage_until_its_retry: heartbeats through the coordinator and
#     its clock.
#   - a_service_of_the_rollout_file_is_not_retried_by_itself: the coordinator's rig of the rollout file.
#   - under_continue_a_host_that_updates_or_waits_for_its_promotion_holds_its_slot: heartbeats through the coordinator.
#
# What those tests reach of `failed_hosts.mojo` (`continues`, `ceiling`, `retrying`, `failed_count`, `in_canary`,
# `at_ceiling`, `failed_holds`) is reached here only by the last test below, which reads `View.failed` and
# `View.stage_done` of a plan with one failed host.
#
# a_plan_that_entered_no_stage_has_no_stage_done reads the plan of the coordinator's group over its fleet; here the
# definition of the group is built by hand (what `def_of` of group_scope.rs makes of a group that names `failed_hosts`
# by default and two stages, the first entered by an operator): a service that runs on the role named for the group,
# with the group's scope, over a fleet whose hosts are recorded under that role.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Class, DeferredReport, Heartbeat, Outcome, Phase, Token, UpdateResult, Version

from hostkeeper_decide.consts import MAX_COUNT, QUIET_START
from hostkeeper_decide.defer import Defers
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.plan import Advance, Plan, Share, StageDef
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.settings import DeferBackoff, FailedHosts, GroupName, GroupScope, clears_by_itself
from hostkeeper_decide.stages import current
from hostkeeper_decide.testing import beat, id, native, version


def _failure(
    target: String, phase: Optional[Phase], class_: Optional[Class], reason: String, detail: String
) raises -> UpdateResult:
    """A failed report of `target`: `phase` and `class_` as given, with `reason` and `detail`."""
    var out = UpdateResult(version(target), Outcome.FAILED)
    out.phase = phase
    out.class_ = class_
    out.reason = Token.parse(reason)
    out.order_try = Optional[UInt64](UInt64(1))
    out.detail = Optional[String](detail)
    return out^


def _busy(phase: Optional[Phase]) raises -> UpdateResult:
    return _failure("2.0", phase, Optional[Class](), "busy", "")


def test_a_failure_clears_by_itself_by_its_reason_and_phase() raises:
    """Proves: which reports are failures the host can clear by itself: a failure of one of the reasons, with no phase
    or before the commit; not a success, a failure with no reason, one after the commit or in the halt, or one of
    another reason. Catches a retried report that changed the host (after its commit) or that says nothing of why."""
    assert_true(clears_by_itself(_busy(Optional[Phase]())))
    assert_true(clears_by_itself(_busy(Optional[Phase](Phase.BEFORE_COMMIT))))
    assert_false(clears_by_itself(_busy(Optional[Phase](Phase.AFTER_COMMIT))))
    assert_false(clears_by_itself(_busy(Optional[Phase](Phase.HALT))))
    var no_reason = _busy(Optional[Phase]())
    no_reason.reason = Optional[Token]()
    assert_false(clears_by_itself(no_reason))
    var succeeded = _busy(Optional[Phase]())
    succeeded.outcome = Outcome.SUCCEEDED
    assert_false(clears_by_itself(succeeded))
    assert_false(clears_by_itself(_failure("2.0", Optional[Phase](), Optional[Class](), "busy_elsewhere", "")))


def _deferring(target: String, reason: String) raises -> Heartbeat:
    """A heartbeat of a host at 1.0 that declined `target` for `reason`."""
    var b = beat("1.0")
    b.deferred = Optional[DeferredReport](DeferredReport(version(target), Token.parse(reason).value().copy(), UInt64(0)))
    return b^


def _streak(defers: Defers, target: String) raises -> String:
    """`reason:episodes` of the streak of the host `h1` and service `web` for `target`, or `none`."""
    var found = defers.streak(id("h1"), "web", version(target))
    if not found:
        return String("none")
    return found.value().reason.as_str() + ":" + String(found.value().episodes)


def test_a_deferrals_streak_counts_episodes_of_one_reason() raises:
    """Proves: the count of a deferral's reason follows the reason, episode by episode: two of one reason then one of
    another is one in a row of the other; a report heard again within an episode counts once; a reason that changes
    within an episode starts the count again; a new target starts it again; and an update under way forgets it.
    Catches a streak that counts heartbeats rather than deferrals, or keeps a reason the host no longer gives."""
    var host = id("h1")
    var defers = Defers()
    defers.observe(host, "web", _deferring("2.0", "a"), True, 1)
    defers.observe(host, "web", _deferring("2.0", "a"), False, 2)
    assert_equal(_streak(defers, "2.0"), "a:1")
    defers.observe(host, "web", _deferring("2.0", "a"), True, 3)
    assert_equal(_streak(defers, "2.0"), "a:2")
    defers.observe(host, "web", _deferring("2.0", "b"), True, 4)
    assert_equal(_streak(defers, "2.0"), "b:1")
    defers.observe(host, "web", _deferring("2.0", "b"), True, 5)
    defers.observe(host, "web", _deferring("2.0", "c"), False, 6)
    assert_equal(_streak(defers, "2.0"), "c:1")
    assert_equal(_streak(defers, "3.0"), "none")
    defers.observe(host, "web", _deferring("3.0", "c"), True, 7)
    assert_equal(_streak(defers, "3.0"), "c:1")
    var updating = beat("1.0")
    updating.updating = Optional[Version](version("3.0"))
    defers.observe(host, "web", updating^, False, 8)
    assert_equal(_streak(defers, "3.0"), "none")


def test_the_retry_waits_as_a_deferral_does() raises:
    """Proves: the wait of the n-th failure in a row is the n-th deferral's: the default backoff of 300 s doubling to
    its cap of 3600 s. Catches a retry schedule that drifts from the deferral's the group's policy names."""
    var backoff = DeferBackoff.default()
    var expected: List[Int] = [300, 600, 1_200, 2_400, 3_600, 3_600]
    for n in range(1, 7):
        assert_equal(backoff.wait(n, 0), expected[n - 1], "failure " + String(n))


def test_a_plan_that_entered_no_stage_has_no_stage_done() raises:
    """Proves: a plan whose first stage waits for an operator's Advance has entered no stage, so no stage of it is
    done, though one of its hosts failed and the group goes on past failed hosts: the failure counts towards a stage
    only once the plan is in one. Catches a failed host that counts as a done stage before any stage was entered, which
    would let the plan enter its second stage without the operator's Advance of the first."""
    var def_ = ServiceDef("web", ["build"])
    var stages = List[StageDef]()
    stages.append(StageDef(Share.percent(50), Advance.MANUAL))
    stages.append(StageDef(Share.percent(100), Advance.AUTO))
    def_.plan = Plan.of_defs(stages^)
    def_.scope = Optional[GroupScope](
        GroupScope(GroupName.parse("build"), Optional[Int](), MAX_COUNT, FailedHosts.CONTINUE, False)
    )
    var now = 2_010
    var f = Fleet(0, QUIET_START)
    var hosts: List[String] = ["b1", "b2", "b3", "b4", "b5", "b6"]
    for i in range(len(hosts)):
        var heartbeat = beat("1.0")
        if hosts[i] == "b1":
            heartbeat.last_update = Optional[UpdateResult](
                _failure(
                    "2.0",
                    Optional[Phase](Phase.BEFORE_COMMIT),
                    Optional[Class](Class.RELEASE),
                    "manifest_invalid",
                    "the manifest does not parse",
                )
            )
        f.record_named_in("web", id(hosts[i]), "build", heartbeat^, now)
    var wants = SMap[Desired]()
    var want = Desired(version("2.0"), RoleLimits.max_updating_default(), RoleLimits())
    wants.put("web", want.copy())
    var view = current(def_, want, native(f, wants), now)
    assert_equal(view.current, 0)
    assert_equal(view.failed(), 1)
    assert_false(view.stage_done())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
