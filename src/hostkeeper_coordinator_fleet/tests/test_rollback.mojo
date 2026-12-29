# =============================================================================
# test_rollback.mojo -- the last good version, the bad ones and the automatic rollback: the plan.
# =============================================================================
#
# The port of the pure half of crates/hostkeeper-coordinator/src/rollback_tests.rs: the rules of `plan` (reconcile.mojo) with
# fleets built beat by beat, every time explicit. Ported as `test_<rust_name>`: one_failure_is_below_the_default_threshold,
# the_threshold_is_the_larger_of_min_hosts_and_the_percentage, a_silent_host_is_neither_a_failure_nor_part_of_the_percentage,
# only_failures_of_the_desired_version_count, environment_before_commit_deferred_and_halt_outcomes_never_roll_back,
# a_manual_service_is_never_rolled_back_by_the_coordinator, without_last_good_the_service_is_blocked_and_not_rolled_back,
# a_halt_beats_a_rollback, nothing_is_planned_in_the_quiet_start, a_bad_version_is_not_ordered_even_if_desired_names_it,
# a_plan_over_a_marked_desired_version_only_sets_the_desired_state, last_good_is_recorded_only_when_converged_and_baked,
# last_good_waits_for_the_bake.
#
# Not ported here, the effects (the two writes of a rollback and what survives a restart), which run a coordinator on the
# files of a directory: they are test_reconcile.mojo's, over a fake backend, under descriptive names, and the Rust names are
# in the rig tests deferred to the Core unit: release_failures_past_the_threshold_roll_desired_back_and_mark_the_version_bad,
# a_crash_between_the_two_writes_is_completed_by_the_next_beat,
# a_restart_after_the_mark_and_before_the_desired_write_finishes_the_rollback,
# a_marked_version_is_held_in_the_status_and_ordered_to_nobody, a_manual_service_stays_blocked_on_the_failed_version,
# an_automatic_service_with_no_last_good_stays_blocked, a_standing_halt_stops_the_rollback,
# last_good_and_bad_survive_a_restart, min_version_clears_last_good_on_the_coordinator,
# a_last_good_that_cannot_be_written_is_not_recorded,
# a_mark_that_cannot_be_written_stays_raised_and_the_rollback_waits, a_manual_service_records_nothing_and_creates_no_ops_file.
# The rollback_definition_tests.rs cases are decide's (test_services.mojo: test_rollback_is_manual_or_automatic,
# test_the_rollback_threshold_is_read_and_bounded).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Class, DeferredReport, Health, Heartbeat, Outcome, Phase, Token, UpdateResult, Version

from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.decide_types import Decision, Gate
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.testing import LEGACY, beat, decide_marked, decide_why, desired, id, role, unhealthy, version

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.reconcile import changes_text
from hostkeeper_coordinator_fleet.testing_rollback import (
    planned,
    AUTO,
    NOW,
    ROLLED_BACK,
    all_at_one,
    converged,
    def_of,
    definition,
    failure,
    farm,
    good,
    plan_for,
    plan_one,
    release,
    started,
)

# Proves: with the default threshold (a quarter of the hosts, at least two) one failed host of six changes nothing and two roll
# the service back: the larger of the two numbers decides.
# Catches: a rollback on a single host, or none when the minimum is met.
def test_one_failure_is_below_the_default_threshold() raises:
    """One failure is below the default threshold."""
    var automatic = def_of(AUTO)
    var shape = release()
    assert_equal(plan_for(automatic, good(), farm(6, 1, shape[0], shape[1])), "")
    assert_equal(plan_for(automatic, good(), farm(6, 2, shape[0], shape[1])), ROLLED_BACK)
    assert_equal(plan_for(automatic, good(), farm(4, 2, shape[0], shape[1])), ROLLED_BACK)
    assert_equal(plan_for(automatic, good(), farm(2, 1, shape[0], shape[1])), "")


# Proves: the threshold is `max(min_hosts, ceil(percent * live / 100))`: ten hosts at 25% need three, six at 40% need three
# (rounded up from 2.4), and a definition may ask for one host.
# Catches: a threshold that is a constant, or one rounded down.
def test_the_threshold_is_the_larger_of_min_hosts_and_the_percentage() raises:
    """The threshold is the larger of min_hosts and the percentage."""
    var shape = release()
    var automatic = def_of(AUTO)
    assert_equal(plan_for(automatic, good(), farm(10, 2, shape[0], shape[1])), "")
    assert_equal(plan_for(automatic, good(), farm(10, 3, shape[0], shape[1])), ROLLED_BACK)
    var forty = def_of(String(AUTO, "\nrollback_after_failed = { percent = 40, min_hosts = 1 }"))
    assert_equal(plan_for(forty, good(), farm(6, 2, shape[0], shape[1])), "")
    assert_equal(plan_for(forty, good(), farm(6, 3, shape[0], shape[1])), ROLLED_BACK)
    var lone = def_of(String(AUTO, "\nrollback_after_failed = { percent = 1, min_hosts = 1 }"))
    assert_equal(plan_for(lone, good(), farm(6, 1, shape[0], shape[1])), ROLLED_BACK)


# Proves: only a live host counts, and it counts against the live hosts: a failed host that has gone silent is neither a
# failure nor a host to take a percentage of.
# Catches: a silent host's failure counted, or a silent host counted in the percentage.
def test_a_silent_host_is_neither_a_failure_nor_part_of_the_percentage() raises:
    """A silent host is neither a failure nor part of the percentage."""
    var shape = release()
    var state = farm(6, 0, shape[0], shape[1])
    state.record_in(String(LEGACY), id("gone1"), role("daemon"), failure(shape[0], shape[1], "2.0"), 1000)
    state.record_in(String(LEGACY), id("gone2"), role("daemon"), failure(shape[0], shape[1], "2.0"), 1000)
    assert_equal(plan_for(def_of(AUTO), good(), state), "")


# Proves: a failure of another version, or of this one on a host that has since reached it, is not a failure of the desired
# version.
# Catches: a failure of 1.5, or one of a host that runs 2.0, counted toward the rollback of 2.0.
def test_only_failures_of_the_desired_version_count() raises:
    """Only failures of the desired version count."""
    var shape = release()
    var state = started()
    state.record_in(String(LEGACY), id("d1"), role("daemon"), failure(shape[0], shape[1], "1.5"), NOW)
    state.record_in(String(LEGACY), id("d2"), role("daemon"), failure(shape[0], shape[1], "1.5"), NOW)
    var ran_it = failure(shape[0], shape[1], "2.0")
    ran_it.version = version("2.0")
    state.record_in(String(LEGACY), id("d3"), role("daemon"), ran_it.copy(), NOW)
    state.record_in(String(LEGACY), id("d4"), role("daemon"), ran_it^, NOW)
    var done = beat("1.0")
    done.last_update = Optional[UpdateResult](UpdateResult(version("2.0"), Outcome.SUCCEEDED))
    state.record_in(String(LEGACY), id("d5"), role("daemon"), done^, NOW)
    assert_equal(plan_for(def_of(AUTO), good(), state), "")


# Proves: environment failures, failures before the commit, deferrals, halts and failures that say nothing about where they
# happened never count, however many hosts report them; a failure after the commit and one at the release gate do.
# Catches: a rollback for a failure of the host's environment, for a halt, or for a deferral.
def test_environment_before_commit_deferred_and_halt_outcomes_never_roll_back() raises:
    """Environment, before-commit, deferred and halt outcomes never roll back."""
    var automatic = def_of(AUTO)
    var never_phase = List[Optional[Phase]]()
    var never_class = List[Optional[Class]]()
    never_phase.append(Phase.BEFORE_COMMIT)
    never_class.append(Class.RELEASE)
    never_phase.append(Phase.GATE_ENVIRONMENT)
    never_class.append(Class.ENVIRONMENT)
    never_phase.append(Phase.GATE_RELEASE)
    never_class.append(Class.ENVIRONMENT)
    never_phase.append(Phase.AFTER_COMMIT)
    never_class.append(Class.ENVIRONMENT)
    never_phase.append(Phase.HALT)
    never_class.append(Class.RELEASE)
    never_phase.append(Phase.HALT)
    never_class.append(Optional[Class]())
    never_phase.append(Optional[Phase]())
    never_class.append(Class.RELEASE)
    never_phase.append(Optional[Phase]())
    never_class.append(Optional[Class]())
    for i in range(len(never_phase)):
        assert_equal(plan_for(automatic, good(), farm(6, 6, never_phase[i], never_class[i])), "")
    var counted_phase = List[Optional[Phase]]()
    var counted_class = List[Optional[Class]]()
    counted_phase.append(Phase.AFTER_COMMIT)
    counted_class.append(Class.RELEASE)
    counted_phase.append(Phase.AFTER_COMMIT)
    counted_class.append(Optional[Class]())
    counted_phase.append(Phase.GATE_RELEASE)
    counted_class.append(Class.RELEASE)
    counted_phase.append(Phase.GATE_RELEASE)
    counted_class.append(Optional[Class]())
    for i in range(len(counted_phase)):
        assert_equal(plan_for(automatic, good(), farm(6, 2, counted_phase[i], counted_class[i])), ROLLED_BACK)
    var state = started()
    for i in range(6):
        var b = beat("1.0")
        var busy = Token.parse("busy")
        b.deferred = Optional[DeferredReport](DeferredReport(version("2.0"), busy.take(), 300))
        state.record_in(String(LEGACY), id(String("d", i)), role("daemon"), b^, NOW)
    assert_equal(plan_for(automatic, good(), state), "")


# Proves: a `manual` service, named or by default, is never rolled back by the coordinator, however many hosts fail.
# Catches: a rollback of a service whose operator never asked for one.
def test_a_manual_service_is_never_rolled_back_by_the_coordinator() raises:
    """A manual service is never rolled back by the coordinator."""
    var shape = release()
    assert_equal(plan_for(def_of(""), good(), farm(6, 6, shape[0], shape[1])), "")
    assert_equal(plan_for(def_of('rollback = "manual"'), good(), farm(6, 6, shape[0], shape[1])), "")


# Proves: without a last good version, or when it is the desired one, there is nothing to roll back to: the service stays
# blocked on the failures and nothing is marked.
# Catches: a version marked bad with nowhere to go back to.
def test_without_last_good_the_service_is_blocked_and_not_rolled_back() raises:
    """Without a last good version the service is blocked and not rolled back."""
    var shape = release()
    var automatic = def_of(AUTO)
    assert_equal(plan_for(automatic, ServiceOps(), farm(6, 6, shape[0], shape[1])), "")
    var itself = ServiceOps()
    itself.last_good = Optional[Version](version("2.0"))
    assert_equal(plan_for(automatic, itself, farm(6, 6, shape[0], shape[1])), "")


# Proves: a standing halt is the stronger stop: while one is up nothing is rolled back and no version is blessed.
# Catches: a rollback of a halted service, or a last good version recorded under a halt.
def test_a_halt_beats_a_rollback() raises:
    """A halt beats a rollback."""
    var shape = release()
    var halted = good()
    halted.halt = Optional[Halt](Halt(String("d1"), String("tainted"), version("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK))
    var automatic = def_of(AUTO)
    assert_equal(plan_for(automatic, halted, farm(6, 6, shape[0], shape[1])), "")
    halted.last_good = Optional[Version]()
    assert_equal(changes_text(planned(automatic, desired("1.0", 0, 0), halted, farm(6, 0, shape[0], shape[1]), OpsState(), NOW)), "")


# Proves: a coordinator that has not finished listening (its quiet start) changes nothing.
# Catches: a rollback decided on the first beats, before the hosts that would outvote a few failures are heard.
def test_nothing_is_planned_in_the_quiet_start() raises:
    """Nothing is planned in the quiet start."""
    var shape = release()
    var state = FleetState(1990, QUIET_START)
    for i in range(6):
        state.record_in(String(LEGACY), id(String("d", i)), role("daemon"), failure(shape[0], shape[1], "2.0"), NOW)
    assert_equal(plan_for(def_of(AUTO), good(), state), "")


# Proves: a version marked bad is not ordered even when the desired state names it, and the same fleet without the mark is
# told to update; another version's mark is no hold, and the unmarked decision knows no marks.
# Catches: a marked version ordered, or a mark of another version that holds this one.
def test_a_bad_version_is_not_ordered_even_if_desired_names_it() raises:
    """A bad version is not ordered even if desired names it."""
    var services = Services.parse(definition(""))
    var all = SMap[Desired]()
    all.put(String(LEGACY), desired("2.0", 0, 0))
    var state = started()
    state.record_in(String(LEGACY), id("d1"), role("daemon"), beat("1.0"), NOW)
    var go = Decision.update(version("2.0"))
    var none = List[Version]()
    assert_true(decide_marked(services, all, none, String(LEGACY), state.fleet, id("d1"), NOW) == go)
    var marked = List[Version]()
    marked.append(version("2.0"))
    assert_true(decide_marked(services, all, marked, String(LEGACY), state.fleet, id("d1"), NOW) == Decision.gate(Gate.BAD))
    var other = List[Version]()
    other.append(version("1.5"))
    assert_true(decide_marked(services, all, other, String(LEGACY), state.fleet, id("d1"), NOW) == go)
    assert_true(decide_why(services, all, String(LEGACY), state.fleet, id("d1"), NOW) == go)


# Proves: when the desired version is already marked bad (the coordinator stopped between its two writes), the plan only
# finishes the rollback, the mark not written twice, and the hosts need not still say so; a manual service whose version
# somebody marked is left to its operator.
# Catches: a mark written twice, a rollback that waits for failures that were the decision, or one made for a manual service.
def test_a_plan_over_a_marked_desired_version_only_sets_the_desired_state() raises:
    """A plan over a marked desired version only sets the desired state."""
    var shape = release()
    var marked = good()
    marked.bad.append(version("2.0"))
    assert_equal(plan_for(def_of(AUTO), marked, farm(6, 2, shape[0], shape[1])), "RollBackTo(1.0)")
    assert_equal(plan_for(def_of(AUTO), marked, farm(6, 0, shape[0], shape[1])), "RollBackTo(1.0)")
    assert_equal(plan_for(def_of(""), marked, farm(6, 2, shape[0], shape[1])), "")


# Proves: the desired version is recorded as last good when every live host runs it, healthy and settled, and not before: not
# while a host is behind, waiting for its promotion, still baking or holding a slot, not in the quiet start, and not for a
# version already recorded or marked bad.
# Catches: a version blessed while a host is behind, pending or in a slot, or one recorded twice or marked bad.
def test_last_good_is_recorded_only_when_converged_and_baked() raises:
    """Last good is recorded only when converged and baked."""
    var plain = def_of(AUTO)
    var none = ServiceOps()
    assert_equal(plan_one(plain, none, converged(all_at_one())), "LastGood(1.0)")
    assert_equal(plan_one(plain, good(), converged(all_at_one())), "")
    var behind = all_at_one()
    behind[0] = beat("0.9")
    assert_equal(plan_one(plain, none, converged(behind)), "")
    var pending = all_at_one()
    pending[0].promotion_pending = True
    assert_equal(plan_one(plain, none, converged(pending)), "")
    var slot = all_at_one()
    var older = failure(Phase.AFTER_COMMIT, Class.RELEASE, "0.9")
    older.version = version("1.0")
    slot[0] = unhealthy(older^)
    assert_equal(plan_one(plain, none, converged(slot)), "")
    var quiet = FleetState(1990, QUIET_START)
    var beats = all_at_one()
    for i in range(len(beats)):
        quiet.record_in(String(LEGACY), id(String("d", i + 1)), role("daemon"), beats[i].copy(), NOW)
    assert_equal(plan_one(plain, none, quiet), "")
    var marked = ServiceOps()
    marked.bad.append(version("1.0"))
    assert_equal(plan_one(plain, marked, converged(all_at_one())), "")


# Proves: with `bake_beats = 2` the version is recorded at the second healthy beat of every host and not at the first.
# Catches: a version recorded before it has baked.
def test_last_good_waits_for_the_bake() raises:
    """Last good waits for the bake."""
    var baking = def_of(String(AUTO, "\nbake_beats = 2"))
    var state = started()
    for round in range(1, 3):
        var beats = all_at_one()
        for i in range(len(beats)):
            state.record_in(String(LEGACY), id(String("d", i + 1)), role("daemon"), beats[i].copy(), NOW + round)
        var expect = String()
        if round == 2:
            expect = "LastGood(1.0)"
        assert_equal(changes_text(planned(baking, desired("1.0", 0, 0), ServiceOps(), state, OpsState(), NOW + round)), expect)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
