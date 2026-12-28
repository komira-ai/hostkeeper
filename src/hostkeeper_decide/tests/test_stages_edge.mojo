# =============================================================================
# test_stages_edge.mojo -- edges of the update plan: a manual stage that comes apart from the stage the plan entered as
# hosts join, a host the plan can never order, `min_up` and a host that is not up, and a failed host of a stage that
# shrank.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/stages_edge_tests.rs. The clock is the number of seconds `NOW`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Outcome, Version

from hostkeeper_decide.assignment import ServiceAssignments
from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.decide_types import Decision, Gate
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.live import is_live
from hostkeeper_decide.marks import Marks
from hostkeeper_decide.ordered import SMap, SSet, pair_key
from hostkeeper_decide.rollouts import Rollout
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.stages import View, reach
from hostkeeper_decide.testing import (
    beat,
    decide_why,
    desired,
    id,
    last,
    native,
    role,
    secs,
    unhealthy,
    version,
)

comptime NOW: Int = 100


def _services(extra: String) raises -> Services:
    return Services.parse('[[service]]\nname = "app"\nroles = ["farm"]\n' + extra + "\n")


def _app(services: Services) raises -> ServiceDef:
    var found = services.get("app")
    if not found:
        raise Error("the services have no app")
    return found.take()


def _want(max_updating: Int, min_up: Int) raises -> Desired:
    var out = desired("2.0", 0, 0)
    out.max_updating.set("farm", max_updating)
    out.min_up.set("farm", min_up)
    return out^


def _fleet(running: List[String]) raises -> Fleet:
    """A fleet whose hosts `h01`.. of `app` run what `running` says, healthy, heard at `NOW`."""
    var out = Fleet(0, QUIET_START)
    for i in range(len(running)):
        var host = "h0" + String(i + 1) if i + 1 < 10 else "h" + String(i + 1)
        out.record_in("app", id(host), role("farm"), beat(running[i]), NOW)
    return out^


def _wants(w: Desired) -> SMap[Desired]:
    var out = SMap[Desired]()
    out.put("app", w.copy())
    return out^


def _n(f: Fleet, w: Desired) raises -> Fleet:
    """`f` as the hosts of `native` for `w`."""
    return native(f, _wants(w))


def _why(s: Services, w: Desired, f: Fleet, host: String) raises -> Decision:
    return decide_why(s, _wants(w), "app", f, id(host), NOW)


def _repeat(running: String, n: Int) -> List[String]:
    var out = List[String]()
    for _ in range(n):
        out.append(running)
    return out^


def test_a_manual_stage_that_comes_apart_as_hosts_join_waits_for_its_advance() raises:
    """Proves: with `[{ percent = 1, manual }, { percent = 10, manual }, 100]` the 10 percent stage adds no host on 10
    hosts and is folded into the first; once an operator enters the first stage and it is done, an eleventh host makes
    the 10 percent stage come apart (2 hosts), and it waits for its own Advance: the plan does not count it as entered
    with the first. Catches: a position kept as the end of the stages folded into the one entered, which lets a manual
    stage go without an operator once hosts join."""
    var s = _services(
        'stages = [{ percent = 1, advance = "manual" }, { percent = 10, advance = "manual" }, 100]'
    )
    var def_ = _app(s)
    var w = _want(10, 0)
    var f = _fleet(_repeat("1.0", 10))
    var unentered = View.at(def_, w, 0, SSet(), _n(f, w), NOW)
    assert_equal(unentered.current, 0, "the first stage waits for an operator")
    var reached = reach(def_, w, unentered^, True, _n(f, w), NOW)
    if not reached:
        raise Error("entered")
    var entered = reached.take().entered
    # h01 rolled; an eleventh host joins.
    var running = List[String]()
    running.append("2.0")
    running.extend(_repeat("1.0", 10))
    var joined = _fleet(running)
    var view = View.at(def_, w, entered, SSet(), _n(joined, w), NOW)
    assert_equal(len(view.stages), 3)
    assert_equal(view.stages[0].hosts, 1)
    assert_equal(view.stages[1].hosts, 2)
    assert_equal(view.stages[2].hosts, 11)
    assert_equal(view.current, 1, "only the first stage is entered")
    var marks = Marks()
    var kept = Rollout()
    kept.version = Optional[Version](version("2.0"))
    kept.entered = entered
    marks.rollouts.put("app", kept^)
    joined.set_marks(marks^)
    assert_equal(_why(s, w, joined, "h11"), Decision.gate(Gate.ADVANCE_WAIT))


def test_a_host_below_its_minimum_version_is_not_in_the_plan() raises:
    """Proves: a host the desired version is below the minimum of is not in the plan: the other hosts roll, the plan is
    finished without it, and its rollout no longer counts as live. Catches: a host never ordered kept in the plan,
    which then never finishes and holds every other service's rollout."""
    var s = _services("")
    var def_ = _app(s)
    var w = _want(10, 0)
    var running = List[String]()
    running.append("2.0")
    running.append("2.0")
    running.append("1.0")
    var f = _fleet(running)
    var entries = ServiceAssignments()
    entries.host_min_versions.put("h03", version("3.0"))
    var marks = Marks()
    marks.assignments.put("app", entries^)
    f.set_marks(marks^)
    assert_equal(_why(s, w, f, "h03"), Decision.gate(Gate.BELOW_MIN_VERSION))
    var view = View.effective(def_, w, Optional[Rollout](), _n(f, w), NOW)
    assert_equal(len(view.members), 2)
    assert_true(view.finished())
    assert_false(is_live(def_, Optional[Desired](w.copy()), _n(f, w), NOW))


def test_an_unhealthy_host_is_ordered_under_a_min_up_its_peers_meet_without_it() raises:
    """Proves: with `min_up = 3` of 3 hosts of the role, a host that is unhealthy is still ordered (its order takes no
    host that is up away), while a host that is up is not. Catches: `min_up` counting the asker's own order against
    hosts that are up when it is down."""
    var s = _services("stages = [100]")
    var w = _want(3, 3)
    var f = _fleet(_repeat("1.0", 3))
    f.record_in("app", id("h01"), role("farm"), unhealthy(beat("1.0")), NOW)
    assert_equal(_why(s, w, f, "h01"), Decision.update(version("2.0")))
    assert_equal(_why(s, w, f, "h02"), Decision.gate(Gate.BELOW_MIN_UP))


def test_a_failed_host_keeps_a_shrunk_stage_undone() raises:
    """Proves: a failed host keeps its stage undone even when the stage shrinks to as many done hosts as it holds: on 8
    hosts with h01, h02 and h04 done and h03 failed, excluding h07 and h08 makes stage 2 three hosts, and h05 is still
    told `stage_failed`. Catches: a stage counted done over a failed host once hosts leave."""
    var s = _services("")
    var w = _want(8, 0)
    var f = _fleet(["2.0", "2.0", "1.0", "2.0", "1.0", "1.0", "1.0", "1.0"])
    f.record_in("app", id("h03"), role("farm"), last(beat("1.0"), "2.0", Outcome.FAILED), secs(100))
    assert_equal(_why(s, w, f, "h05"), Decision.gate(Gate.STAGE_FAILED))
    var marks = Marks()
    _ = marks.excluded.add(pair_key("app", "h07"))
    _ = marks.excluded.add(pair_key("app", "h08"))
    f.set_marks(marks^)
    assert_equal(_why(s, w, f, "h05"), Decision.gate(Gate.STAGE_FAILED))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
