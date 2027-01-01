# =============================================================================
# test_failure_runs.mojo -- a run of failures the host can clear by itself, over the fleet alone.
# =============================================================================
#
# The port of `a_run_of_failures_counts_each_failure_once_and_ends_at_another_report` of
# crates/hostkeeper-coordinator/src/failed_hosts_tests.rs, which hostkeeper_decide's test_failed_hosts.mojo leaves out for it needs
# the retry of a fleet (`FleetState` here). The other tests of that Rust file are held by decide's tests, or run a `Farm` (a
# coordinator over its enrollment and its alerts), which the groups package ports (test_failed_hosts_plan.mojo,
# test_failed_hosts_slots.mojo, test_failed_hosts_retry.mojo, test_failed_hosts_backoff.mojo and test_failed_hosts_deferral.mojo):
#   a_failed_host_counts_as_done_failed_and_the_rest_of_the_group_is_ordered, under_stop_a_failed_host_holds_its_stage,
#   failed_hosts_that_reach_the_ceiling_stop_the_plan, failures_the_host_can_clear_count_for_no_ceiling,
#   a_failed_host_that_is_not_healthy_holds_no_slot_of_a_plan_that_goes_on,
#   a_failure_the_host_can_clear_is_ordered_again_after_the_backoff, only_a_failure_the_host_can_clear_is_retried,
#   a_deferral_that_repeats_its_reason_is_an_alert_and_holds_nobody_else, a_ceiling_counts_only_the_failures_the_host_cannot_clear,
#   a_canary_holds_the_plan_only_while_it_is_the_current_stage,
#   under_stop_a_failure_the_host_can_clear_holds_its_stage_until_its_retry, a_service_of_the_rollout_file_is_not_retried_by_itself and
#   under_continue_a_host_that_updates_or_waits_for_its_promotion_holds_its_slot.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Heartbeat, Outcome, Platform, Token, UpdateResult, Version

from hostkeeper_decide.settings import DeferBackoff
from hostkeeper_decide.testing import id, role, version

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.testing import WEB, runs


def _fails(target: String, order_try: UInt64, reason: String) raises -> Heartbeat:
    """The beat of `web` at 1.0 whose last update to `target` failed with `reason` at the try `order_try`."""
    var one = runs(String(WEB), "1.0")
    var report = UpdateResult(version(target), Outcome.FAILED)
    report.reason = Token.parse(reason)
    report.order_try = Optional[UInt64](order_try)
    one.last_update = Optional[UpdateResult](report^)
    return one.as_heartbeat(Platform.LINUX_X86_64)


def _hear(mut state: FleetState, beat: Heartbeat, at: Int) raises -> Bool:
    """`d1` heartbeats `web`; whether the fleet then set its failure aside."""
    state.record_in(String(WEB), id("d1"), role("daemon"), beat.copy(), at)
    return state.retry_by_itself(String(WEB), id("d1"), DeferBackoff(10, 2, 1000), at)


# Proves: a run of failures the host can clear by itself counts each failure once, a heartbeat that repeats a report adding
# nothing and not moving the wait, the n-th waiting twice the one before; an operator's set-aside plus an update seen make the same
# report a new failure; another version starts the run again; a failure the host cannot clear ends it, and so does the release of
# a host that is final.
# Catches: a backoff that grows with every heartbeat that repeats the report, a count carried to another version, or a run that
# outlives a failure an operator must see.
def test_a_run_of_failures_counts_each_failure_once_and_ends_at_another_report() raises:
    """A run of failures counts each failure once and ends at another report."""
    var state = FleetState(0, 0)
    var web = String(WEB)
    var host = id("d1")
    assert_false(_hear(state, _fails("2.0", 1, "busy"), 100))
    assert_false(_hear(state, _fails("2.0", 1, "busy"), 109))
    assert_equal(state.failures_in_a_row(web, host).value(), 1)
    assert_false(Bool(state.failing(web, host)))
    assert_true(_hear(state, _fails("2.0", 1, "busy"), 110))
    var run = state.failing(web, host)
    assert_equal(run.value().failures, 1)
    assert_equal(run.value().report.order_try.value(), 1)
    # The second failure waits 20 s.
    assert_false(_hear(state, _fails("2.0", 2, "busy"), 200))
    assert_false(Bool(state.failing(web, host)))
    assert_false(_hear(state, _fails("2.0", 2, "busy"), 219))
    assert_equal(state.failures_in_a_row(web, host).value(), 2)
    # An operator sets the second aside; a failure heard after the host was seen updating is the run's third, though its report is
    # the second's again (a daemon that names no new try).
    state.set_aside(web, host)
    var updating = runs(web, "1.0")
    updating.updating = Optional[Version](version("2.0"))
    assert_false(_hear(state, updating.as_heartbeat(Platform.LINUX_X86_64), 250))
    assert_false(_hear(state, _fails("2.0", 2, "busy"), 300))
    assert_equal(state.failures_in_a_row(web, host).value(), 3)
    assert_false(_hear(state, _fails("2.0", 3, "no_space"), 339))
    assert_equal(state.failures_in_a_row(web, host).value(), 4)
    # Another version starts the run again.
    assert_false(_hear(state, _fails("2.1", 4, "busy"), 400))
    assert_equal(state.failures_in_a_row(web, host).value(), 1)
    assert_true(_hear(state, _fails("2.1", 4, "busy"), 410))
    # A failure the host cannot clear ends it.
    assert_false(_hear(state, _fails("2.1", 5, "manifest_invalid"), 500))
    assert_false(Bool(state.failures_in_a_row(web, host)))
    assert_false(_hear(state, _fails("2.1", 6, "busy"), 600))
    assert_true(state.release_if_final(host, 10_000))
    assert_false(Bool(state.failures_in_a_row(web, host)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
