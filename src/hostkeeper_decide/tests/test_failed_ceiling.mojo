# =============================================================================
# test_failed_ceiling.mojo -- the ceiling of failed hosts, the failures a host clears by itself, the canary's hold, and
# a failed canary.
# =============================================================================
#
# New behaviour tests of crates/hostkeeper-coordinator/src/failed_hosts.rs (`ceiling`, `retrying`, `View.at_ceiling`,
# `View.failed_holds`, `View.in_canary`) over the plan of a group's package built by hand, and the two decisions of
# `a_failed_canary_blocks_the_service_and_orders_nobody_else` of bake_canary_tests.rs that need no
# `converge_service` (its last assertion, the service's state, is not ported). The tests of failed_hosts_tests.rs that
# reach the ceiling run a `Farm` and are not ported (test_failed_hosts.mojo lists them); these assert the same facts
# on the plan itself: a ceiling of two at a quarter of four hosts, the failures `busy` counts for none, the canary's
# stop, and `STOP`'s.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Class, Outcome, Phase, Token, UpdateResult

from hostkeeper_decide.consts import MAX_COUNT, QUIET_START
from hostkeeper_decide.decide_types import Decision, Gate
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap, SSet
from hostkeeper_decide.plan import Advance, Plan, Share, StageDef
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import FailThreshold, FailedHosts, GroupName, GroupScope
from hostkeeper_decide.stages import View, current
from hostkeeper_decide.testing import LEGACY, beat, decide_why, desired, id, last, native, role, version

comptime NOW: Int = 2_010


def _failure(reason: String, phase: Optional[Phase]) raises -> UpdateResult:
    """A failed report of `2.0` for `reason`, in `phase`."""
    var out = UpdateResult(version("2.0"), Outcome.FAILED)
    out.phase = phase
    out.class_ = Optional[Class](Class.RELEASE)
    out.reason = Token.parse(reason)
    out.order_try = Optional[UInt64](UInt64(1))
    out.detail = Optional[String](String("a failure"))
    return out^


def _invalid() raises -> UpdateResult:
    """A failure the host cannot clear by itself: the manifest does not parse."""
    return _failure("manifest_invalid", Optional[Phase](Phase.BEFORE_COMMIT))


def _busy() raises -> UpdateResult:
    """A failure the host clears by itself: another update runs."""
    return _failure("busy", Optional[Phase]())


def _def(failed_hosts: FailedHosts, canary: Bool, threshold: FailThreshold) raises -> ServiceDef:
    """The package `web` of the group `build`, in one stage of every host, after a canary of one when `canary` is set."""
    var def_ = ServiceDef("web", ["build"])
    var stages = List[StageDef]()
    if canary:
        stages.append(StageDef(Share.hosts(1), Advance.AUTO))
    stages.append(StageDef(Share.percent(100), Advance.AUTO))
    def_.plan = Plan.of_defs(stages^)
    def_.scope = Optional[GroupScope](
        GroupScope(GroupName.parse("build"), Optional[Int](), MAX_COUNT, failed_hosts, False)
    )
    def_.rollback_after_failed = threshold.copy()
    return def_^


def _plan(
    def_: ServiceDef,
    hosts: Int,
    failed: List[String],
    reports: List[UpdateResult],
    done: List[String],
    entered: Int = 0,
) raises -> View:
    """The plan of `def_` for 2.0 over `hosts` hosts `b1`, `b2`, ... that run 1.0: those of `failed` failed it for the
    report of the same place of `reports`, and those of `done` run 2.0. With `entered` above 0 the plan has entered
    that many stages of the rollout file already (what the ops store keeps), else it is where the fleet puts it."""
    var f = Fleet(0, QUIET_START)
    for i in range(hosts):
        var name = String("b") + String(i + 1)
        var heartbeat = beat("1.0")
        for j in range(len(done)):
            if done[j] == name:
                heartbeat = beat("2.0")
        for j in range(len(failed)):
            if failed[j] == name:
                heartbeat.last_update = Optional[UpdateResult](reports[j].copy())
        f.record_named_in("web", id(name), "build", heartbeat^, NOW)
    var wants = SMap[Desired]()
    var want = Desired(version("2.0"), RoleLimits.max_updating_default(), RoleLimits())
    wants.put("web", want.copy())
    if entered > 0:
        return View.at(def_, want, entered, SSet(), native(f, wants), NOW)
    return current(def_, want, native(f, wants), NOW)


def _ceiling(view: View) -> Int:
    """The ceiling of `view`, or -1 for none."""
    if view.ceiling:
        return view.ceiling.value()
    return -1


def test_the_ceiling_is_the_larger_of_the_percent_of_the_hosts_and_the_minimum() raises:
    """Proves: under `CONTINUE` the ceiling of a plan is the larger of `rollback_after_failed`'s percent of its hosts,
    rounded up, and its `min_hosts` (25 percent and 2 of 4 hosts is 2, of 12 is 3; 50 percent and 1 of 6 is 3); under
    `STOP` the plan has none. Catches a ceiling counted over another number of hosts, rounded down, or kept under a
    group that stops at a failed host."""
    var none = List[String]()
    var reports = List[UpdateResult]()
    var keep = FailThreshold.default()
    var four = _plan(_def(FailedHosts.CONTINUE, False, keep), 4, none, reports, none)
    assert_equal(_ceiling(four), 2)
    var twelve = _plan(_def(FailedHosts.CONTINUE, False, keep), 12, none, reports, none)
    assert_equal(_ceiling(twelve), 3)
    var half = _plan(_def(FailedHosts.CONTINUE, False, FailThreshold(50, 1)), 6, none, reports, none)
    assert_equal(_ceiling(half), 3)
    var stops = _plan(_def(FailedHosts.STOP, False, keep), 6, none, reports, none)
    assert_equal(_ceiling(stops), -1)
    assert_false(stops.at_ceiling())


def test_failures_the_host_can_clear_count_for_no_ceiling() raises:
    """Proves: in a group of six under `CONTINUE`, two hosts that failed for a moment (`busy`) are two failed hosts that
    the coordinator retries: they count for no ceiling, so the plan is not at its ceiling of two and no failed host
    holds it. Catches a plan stopped by hosts that were busy for a moment, which say nothing of the release."""
    var failed: List[String] = ["b1", "b2"]
    var reports = List[UpdateResult]()
    reports.append(_busy())
    reports.append(_busy())
    var view = _plan(_def(FailedHosts.CONTINUE, False, FailThreshold.default()), 6, failed, reports, List[String]())
    assert_equal(view.failed(), 2)
    assert_equal(view.retrying, 2)
    assert_false(view.at_ceiling())
    assert_false(view.failed_holds())


def test_a_ceiling_counts_only_the_failures_the_host_cannot_clear() raises:
    """Proves: with a ceiling of two, a failure the host can clear and one it cannot are one failure towards it (the plan
    goes on); a second one it cannot clear reaches it, and the ceiling is reached at as many failures, not past them
    (two of the failures the host cannot clear stop a plan of six). Catches a ceiling that counts the failures the
    coordinator retries, or one reached only a failure late."""
    var def_ = _def(FailedHosts.CONTINUE, False, FailThreshold.default())
    var failed: List[String] = ["b1", "b2"]
    var reports = List[UpdateResult]()
    reports.append(_busy())
    reports.append(_invalid())
    var mixed = _plan(def_, 6, failed, reports, List[String]())
    assert_equal(mixed.failed(), 2)
    assert_equal(mixed.retrying, 1)
    assert_false(mixed.at_ceiling())
    assert_false(mixed.failed_holds())
    failed.append("b3")
    reports.append(_invalid())
    var reached = _plan(def_, 6, failed, reports, List[String]())
    assert_equal(reached.failed(), 3)
    assert_equal(reached.retrying, 1)
    assert_true(reached.at_ceiling())
    assert_true(reached.failed_holds())
    var two: List[String] = ["b1", "b2"]
    var invalid = List[UpdateResult]()
    invalid.append(_invalid())
    invalid.append(_invalid())
    var exact = _plan(def_, 6, two, invalid, List[String]())
    assert_equal(exact.retrying, 0)
    assert_true(exact.at_ceiling(), "as many failed as the ceiling is the ceiling")
    assert_true(exact.failed_holds())


def test_a_canary_holds_the_plan_only_while_it_is_the_current_stage() raises:
    """Proves: under `CONTINUE` a failed canary holds the plan while the canary is the current stage, though the
    ceiling is far off; once the canary is done, a failed host of the next stage holds nothing below the ceiling.
    Catches a canary that stops nothing under `CONTINUE`, or a plan that keeps the canary's stop for every later
    failure."""
    var def_ = _def(FailedHosts.CONTINUE, True, FailThreshold.default())
    var failed: List[String] = ["b1"]
    var reports = List[UpdateResult]()
    reports.append(_invalid())
    var canary = _plan(def_, 6, failed, reports, List[String]())
    assert_equal(canary.current, 1)
    assert_true(canary.in_canary())
    assert_false(canary.at_ceiling())
    assert_true(canary.failed_holds())
    var later_failed: List[String] = ["b2"]
    var done: List[String] = ["b1"]
    var after = _plan(def_, 6, later_failed, reports, done, 2)
    assert_equal(after.current, 2)
    assert_false(after.in_canary())
    assert_equal(after.failed(), 1)
    assert_false(after.at_ceiling())
    assert_false(after.failed_holds())


def test_under_stop_a_failed_host_holds_its_stage_whatever_it_failed_for() raises:
    """Proves: under `STOP` one failed host holds the plan, whether it failed for a reason it can clear by itself or
    not, and that failure is no ceiling: the plan has none and counts no retried host. Catches a group that stops at a
    failed host but lets a retried one go past."""
    var failed: List[String] = ["b1"]
    var reports = List[UpdateResult]()
    reports.append(_busy())
    var view = _plan(_def(FailedHosts.STOP, False, FailThreshold.default()), 6, failed, reports, List[String]())
    assert_equal(view.failed(), 1)
    assert_equal(view.retrying, 0)
    assert_false(view.at_ceiling())
    assert_true(view.failed_holds())


def _services(extra: String) raises -> Services:
    return Services.parse(String("[[service]]\nname = \"kbf\"\n") + extra + String("\nroles = [\"daemon\"]\n"))


def _why(s: Services, f: Fleet, host: String, now: Int) raises -> Decision:
    var all = SMap[Desired]()
    all.put(String(LEGACY), desired("2.0", 0, 0))
    return decide_why(s, all, String(LEGACY), f, id(host), now)


def test_a_failed_canary_leaves_the_other_hosts_stage_failed() raises:
    """Proves: with a canary of one that failed (the host a ran 2.0 and reported the failure), the hosts b and c, which
    have not started, are told the stage failed and ordered nothing. Catches a failed canary that lets the other hosts
    be ordered, and so the release go on past it."""
    var s = _services("canary = { count = 1 }")
    var f = Fleet(0, QUIET_START)
    var hosts: List[String] = ["a", "b", "c"]
    for i in range(len(hosts)):
        f.record_in(String(LEGACY), id(hosts[i]), role("daemon"), beat("1.0"), 100)
    f.record_in(String(LEGACY), id("a"), role("daemon"), last(beat("1.0"), "2.0", Outcome.FAILED), 115)
    f.record_in(String(LEGACY), id("b"), role("daemon"), beat("1.0"), 115)
    f.record_in(String(LEGACY), id("c"), role("daemon"), beat("1.0"), 115)
    assert_equal(_why(s, f, "b", 115), Decision.gate(Gate.STAGE_FAILED))
    assert_equal(_why(s, f, "c", 115), Decision.gate(Gate.STAGE_FAILED))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
