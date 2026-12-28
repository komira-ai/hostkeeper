# =============================================================================
# test_live.mojo -- which services' rollouts take the farm's `--live-rollouts`.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/live_tests.rs: only a service that is moving, one of its hosts
# updating, under an order or baking, or its plan under way, is live; a failed host keeps a slot of its own service,
# against its role's `max_updating`, but a halted service, or one whose only occupants are failed hosts with nothing
# ordered or updating, holds no other service's rollout; and the plan `Releases.Status` answers names the services it
# waits on. Every time is explicit; the fleets are built beat by beat.
#
# Every Rust test of the file is ported. The plan of `Releases.Status` is the Rust `plan_proto` (rollouts.rs), which
# is proto mapping and is not in this package: `_plan` below is its pure half, the order of its checks and the facts it
# reads (`stages.current`, `live.is_live`, `queue.orderable`, `queue.live_elsewhere`, `View.wait`), with the wait
# spelled as `Wait.as_str` (`none` for no wait, `nothing_to_order` for a plan that yields with nothing to order). The
# other file of the Rust group, live_converged_tests.rs, is test_live_converged.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, Heartbeat, Outcome, Version

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.decide_types import Decision, Gate
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.live import is_live
from hostkeeper_decide.marks import HoldMark, HoldScope, Marks
from hostkeeper_decide.ordered import SMap, pair_key
from hostkeeper_decide.queue import NamedLive, live_elsewhere
from hostkeeper_decide.queue import orderable as queue_orderable
from hostkeeper_decide.rollouts import Rollout
from hostkeeper_decide.services import Services
from hostkeeper_decide.stage_types import HostState, Wait
from hostkeeper_decide.stages import View, current
from hostkeeper_decide.testing import (
    beat,
    decide_why,
    id,
    last,
    native,
    role,
    secs,
    unhealthy,
    updating,
    version,
)

comptime NOW: Int = 100

comptime SERVICES: StaticString = """[[service]]
name = "a"
bake_beats = 2
roles = ["daemon"]
[[service]]
name = "b"
roles = ["daemon"]
[[service]]
name = "c"
roles = ["daemon"]
"""
"""`a` and `b` run on daemons; `a` bakes for two beats, `b` for none. `c` runs on daemons too. All have the default
plan."""


def _services() raises -> Services:
    return Services.parse(String(SERVICES))


def _want(target: String, max_updating: Int) raises -> Desired:
    """A desired state of `target` with the `max_updating` of the daemons given (and no `min_up` for them)."""
    var limit = RoleLimits()
    limit.set("daemon", max_updating)
    var min_up = RoleLimits()
    min_up.set("daemon", 0)
    return Desired(version(target), limit^, min_up^)


def _all() raises -> SMap[Desired]:
    """`a` wants 2.0 and `b` wants 5.0; `c` has no desired state."""
    var out = SMap[Desired]()
    out.put("a", _want("2.0", 2))
    out.put("b", _want("5.0", 2))
    return out^


def _farm(var a_beat: Heartbeat) raises -> Fleet:
    """A fleet past its quiet start with `--live-rollouts` 1, in which `a` runs on `a1` as `a_beat` says and `b` runs
    1.0 on `b1` and `b2`, all heard at 100 s. The coordinator heard `a1` at 1.0 first, at 85 s, so a bake of 2.0 there
    follows an update it saw."""
    var f = Fleet(0, QUIET_START)
    f.record_in("a", id("a1"), role("daemon"), beat("1.0"), secs(85))
    f.record_in("a", id("a1"), role("daemon"), a_beat^, secs(NOW))
    f.record_in("b", id("b1"), role("daemon"), beat("1.0"), secs(NOW))
    f.record_in("b", id("b2"), role("daemon"), beat("1.0"), secs(NOW))
    return f^


def _why(f: Fleet, service: String, host: String) raises -> Decision:
    """The decision for `host` of `service` at 100 s."""
    return decide_why(_services(), _all(), service, f, id(host), secs(NOW))


def _go_b() raises -> Decision:
    return Decision.update(version("5.0"))


def _elsewhere() -> Decision:
    return Decision.gate(Gate.ROLLOUT_ELSEWHERE)


def _a_live(f: Fleet) raises -> Bool:
    """Whether `a`'s rollout is live at 100 s."""
    var s = _services()
    var def_ = s.get("a").value().copy()
    var wants = _all()
    return is_live(def_, wants.get("a"), native(f, wants), secs(NOW))


struct _Plan(Copyable, Movable):
    """What the plan `Releases.Status` answers says that these tests read."""

    var waiting: String
    """`none`, `nothing_to_order` or the word of the wait."""
    var waiting_on: List[String]
    """The services the plan waits on, in order."""
    var waiting_on_why: List[NamedLive]
    """Why each is live."""

    def __init__(out self):
        self.waiting = String("none")
        self.waiting_on = List[String]()
        self.waiting_on_why = List[NamedLive]()


def _plan(f: Fleet, service: String, halted: Bool) raises -> _Plan:
    """The plan `Releases.Status` answers for `service`, halted or not (`plan_proto` of rollouts.rs)."""
    var file = _services()
    var wants = _all()
    var fleet = native(f, wants)
    var def_ = file.get(service).value().copy()
    var want = wants.get(service).value().copy()
    var view = current(def_, want, fleet, secs(NOW))
    var some = Optional[Desired](want.copy())
    var yields = (
        len(view.members) > 0
        and not is_live(def_, some, fleet, secs(NOW))
        and not queue_orderable(def_, some, fleet, secs(NOW))
    )
    var waiting = Optional[Wait]()
    var live_on = List[NamedLive]()
    if view.finished():
        pass
    elif halted:
        waiting = Optional[Wait](Wait.HALTED)
    elif view.paused:
        waiting = Optional[Wait](Wait.PAUSED)
    elif fleet.is_quiet(secs(NOW)):
        waiting = Optional[Wait](Wait.QUIET)
    elif yields:
        waiting = view.wait(def_, want, fleet, secs(NOW))
    else:
        var held = live_elsewhere(file, wants, def_.name, fleet, secs(NOW))
        if held:
            live_on = held.take()
            waiting = Optional[Wait](Wait.ROLLOUT_ELSEWHERE)
        else:
            waiting = view.wait(def_, want, fleet, secs(NOW))
    var out = _Plan()
    if yields and not waiting and not view.finished():
        out.waiting = String("nothing_to_order")
    elif waiting:
        out.waiting = String(waiting.value().as_str())
    for i in range(len(live_on)):
        out.waiting_on.append(live_on[i].name)
    out.waiting_on_why = live_on^
    return out^


def _names_text(names: List[String]) -> String:
    var out = String()
    for i in range(len(names)):
        if i > 0:
            out += ","
        out += names[i]
    return out^


def _failed(running: String) raises -> Heartbeat:
    """A heartbeat of a host whose update or install of `a` to 2.0 failed and that is unhealthy, running `running`:
    1.0 after a rollback, 2.0 when the failure halted and left it installed."""
    return unhealthy(last(beat(running), "2.0", Outcome.FAILED))


def _halt(mut f: Fleet, service: String):
    var marks = Marks()
    _ = marks.halted.add(service)
    f.set_marks(marks^)


def _hold_of_a1() -> HoldMark:
    """A hold of `a` on `a1`, as the ops file keeps it."""
    var hold = HoldMark("a", HoldScope.host("a1"))
    hold.reason = String("investigating")
    hold.by = String("operator")
    hold.at_unix = UInt64(1_800_000_000)
    return hold^


def _view_of_a(f: Fleet) raises -> View:
    var s = _services()
    var def_ = s.get("a").value().copy()
    var wants = _all()
    return View.effective(def_, wants.get("a").value().copy(), Optional[Rollout](), native(f, wants), secs(NOW))


def _state_of(view: View, host: String) raises -> HostState:
    for i in range(len(view.members)):
        if view.members[i].id.as_str() == host:
            return view.members[i].state
    raise Error("no member " + host)


def test_a_halted_service_whose_only_host_failed_holds_no_other_services_rollout() raises:
    """Proves: `a`'s only host failed its update and `a` is halted; `b`'s desired state is set and both its hosts are
    ordered, and its plan waits for nothing elsewhere. Held both ways the failure leaves the host: rolled back to 1.0,
    or halted at 2.0 with the service installed and never started (unhealthy at the version it failed). A halt also
    ends a bake's hold: a host healthy at 2.0 that has not finished baking holds `b` until `a` is halted. Catches a
    halted rollout that orders nothing keeping the farm's one live rollout from every other service."""
    var runnings = List[String]()
    runnings.append("1.0")
    runnings.append("2.0")
    for i in range(len(runnings)):
        var running = runnings[i]
        var f = _farm(_failed(running))
        _halt(f, "a")
        assert_false(_a_live(f), "a at " + running)
        assert_equal(_why(f, "b", "b1"), _go_b(), "b1, a at " + running)
        assert_equal(_why(f, "b", "b2"), _go_b(), "b2, a at " + running)
        var b = _plan(f, "b", False)
        assert_equal(b.waiting, "none", "a at " + running)
        assert_equal(_names_text(b.waiting_on), "", "a at " + running)
    var f = _farm(beat("2.0"))
    assert_true(_a_live(f), "a1 bakes 2.0")
    _halt(f, "a")
    assert_false(_a_live(f), "a halted while a1 bakes")
    assert_equal(_why(f, "b", "b1"), _go_b(), "a halted while a1 bakes")


def test_a_failed_unhealthy_host_with_nothing_ordered_holds_no_other_services_rollout() raises:
    """Proves: as above with `a` not halted: its failed host is still unhealthy and nothing is ordered or updating.
    `b`'s hosts are ordered all the same, and `a`'s failed host still counts against `a`'s own `max_updating`: with a
    limit of 1 and a newer version, `a`'s other host is held with `no_slot`. Catches a failed host that holds the
    others' rollouts while its own service is not halted, and a failure that stops counting against its own service."""
    var runnings = List[String]()
    runnings.append("1.0")
    runnings.append("2.0")
    for i in range(len(runnings)):
        var running = runnings[i]
        var f = _farm(_failed(running))
        assert_false(_a_live(f), "a at " + running)
        assert_equal(_why(f, "b", "b1"), _go_b(), "a at " + running)
        assert_equal(_why(f, "b", "b2"), _go_b(), "a at " + running)
    var f = _farm(_failed("1.0"))
    f.record_in("a", id("a2"), role("daemon"), beat("1.0"), secs(NOW))
    var newer = SMap[Desired]()
    newer.put("a", _want("3.0", 1))
    assert_equal(decide_why(_services(), newer, "a", f, id("a2"), secs(NOW)), Decision.gate(Gate.NO_SLOT))


def test_while_a_genuinely_updates_or_bakes_a_host_b_waits_and_its_plan_names_a() raises:
    """Proves, the converse that stays: while `a` genuinely moves a host, `b` waits with `rollout_elsewhere` and its
    plan names `a`: `a1` under an order not yet reported, updating, with its promotion pending, or baking 2.0 (one
    healthy beat of two). A failed host beside a host that updates does not free the slot either, nor does a halt
    while an update runs. Catches the fix freeing the farm's slot from a service that is in the middle of an update."""
    var cases = List[String]()
    var fleets = List[Fleet]()
    cases.append("updating")
    fleets.append(_farm(updating(beat("1.0"), "2.0")))
    var pending = beat("2.0")
    pending.promotion_pending = True
    cases.append("pending")
    fleets.append(_farm(pending^))
    cases.append("baking")
    fleets.append(_farm(beat("2.0")))
    var ordered = _farm(beat("1.0"))
    ordered.order("a", id("a1"), version("2.0"), secs(NOW))
    cases.append("ordered")
    fleets.append(ordered^)
    var beside = _farm(_failed("1.0"))
    beside.record_in("a", id("a2"), role("daemon"), updating(beat("1.0"), "2.0"), secs(NOW))
    cases.append("failed beside an update")
    fleets.append(beside.copy())
    _halt(beside, "a")
    cases.append("halted mid-update")
    fleets.append(beside^)
    for i in range(len(cases)):
        assert_true(_a_live(fleets[i]), cases[i])
        assert_equal(_why(fleets[i], "b", "b1"), _elsewhere(), cases[i])
        var b = _plan(fleets[i], "b", False)
        assert_equal(b.waiting, "rollout_elsewhere", cases[i])
        assert_equal(_names_text(b.waiting_on), "a", cases[i])


def test_a_host_left_unhealthy_at_the_version_it_failed_is_failed_and_bakes_nothing() raises:
    """Proves: the host of the incident, which failed its first install of `a` at 2.0 and reports it unhealthy at 2.0,
    is `failed` in `a`'s plan (not `updating`), so `a`'s plan, with a host left to roll, is held by it (`stage_failed`)
    and is not live: `b` is ordered. Once it beats healthy it is no longer `failed`. Catches a halted install read as
    an update still running or a bake, which holds every other service until an operator abandons the host."""
    var f = _farm(_failed("2.0"))
    f.record_in("a", id("a2"), role("daemon"), beat("1.0"), secs(NOW))
    var view = _view_of_a(f)
    assert_equal(_state_of(view, "a1"), HostState.FAILED)
    assert_equal(_why(f, "a", "a2"), Decision.gate(Gate.STAGE_FAILED))
    assert_false(_a_live(f))
    assert_equal(_why(f, "b", "b1"), _go_b())
    assert_equal(_plan(f, "a", False).waiting, "failed_host")

    var healthy = _failed("2.0")
    healthy.health = Health.HEALTHY
    var g = _farm(healthy^)
    var again = _view_of_a(g)
    assert_true(again.members[0].state != HostState.FAILED, "healthy again")


def test_a_host_left_at_the_version_it_failed_updates_again_under_a_new_order() raises:
    """Proves: a host left unhealthy at the version it failed is `updating` again, and `a` is live again, once it runs
    that version's update a second time: under a new order of it, or reporting it updating. Catches a failed host read
    as failed while it runs an update, which would let another service roll beside a live update."""
    var cases = List[String]()
    var fleets = List[Fleet]()
    var ordered = _farm(_failed("2.0"))
    ordered.order("a", id("a1"), version("2.0"), secs(NOW))
    cases.append("ordered")
    fleets.append(ordered^)
    cases.append("updating")
    fleets.append(_farm(updating(_failed("2.0"), "2.0")))
    for i in range(len(cases)):
        var view = _view_of_a(fleets[i])
        assert_equal(view.members[0].state, HostState.UPDATING, cases[i])
        assert_true(_a_live(fleets[i]), cases[i])
        assert_equal(_why(fleets[i], "b", "b1"), _elsewhere(), cases[i])


def test_a_plan_that_waits_elsewhere_names_every_live_service_and_no_other_does() raises:
    """Proves: with `--live-rollouts` 2, `c` (no desired state, a host updating) and `a` (a host updating) are both
    live; `b` waits and its plan names both, in name order. With one of them live, `b` does not wait and names none; a
    halted plan of `b` names none either, whatever is live. Catches a name list that is set while the plan does not
    wait elsewhere, and one that leaves a live service out."""
    var f = _farm(updating(beat("1.0"), "2.0"))
    f.set_live_rollouts(2)
    f.record_in("c", id("c1"), role("daemon"), updating(beat("1.0"), "2.0"), secs(NOW))
    var b = _plan(f, "b", False)
    assert_equal(b.waiting, "rollout_elsewhere")
    assert_equal(_names_text(b.waiting_on), "a,c")
    assert_equal(_names_text(_plan(f, "b", True).waiting_on), "")

    f.record_in("c", id("c1"), role("daemon"), beat("2.0"), secs(NOW))
    var after = _plan(f, "b", False)
    assert_equal(after.waiting, "none")
    assert_equal(_names_text(after.waiting_on), "")


def test_a_bake_an_operator_took_out_of_the_plan_or_marked_bad_holds_no_other_service() raises:
    """Proves: `a1` is healthy at 2.0 with its bake not finished, so `a` is live and `b` waits; the bake no longer
    holds `b` once an operator excludes `a1` from `a`, holds `a` on it, or marks 2.0 of `a` bad. A held host whose
    promotion is pending holds `b` no more than a held bake does. Catches a bake an operator took out of the plan, or
    of a version marked bad, and a held host's pending promotion, keeping the farm's one live rollout."""
    var baking = _farm(beat("2.0"))
    assert_true(_a_live(baking))
    assert_equal(_why(baking, "b", "b1"), _elsewhere())
    var cases = List[String]()
    cases.append("excluded")
    cases.append("held")
    cases.append("marked bad")
    for i in range(len(cases)):
        var marks = Marks()
        if i == 0:
            _ = marks.excluded.add(pair_key("a", "a1"))
        elif i == 1:
            marks.holds.append(_hold_of_a1())
        else:
            var bad = List[Version]()
            bad.append(version("2.0"))
            marks.bad.put("a", bad^)
        var f = baking.copy()
        f.set_marks(marks^)
        assert_false(_a_live(f), cases[i])
        assert_equal(_why(f, "b", "b1"), _go_b(), cases[i])

    var pending = beat("2.0")
    pending.promotion_pending = True
    var f = _farm(pending^)
    assert_true(_a_live(f), "a1's promotion pending")
    var held = Marks()
    held.holds.append(_hold_of_a1())
    f.set_marks(held^)
    assert_false(_a_live(f), "a1 held with its promotion pending")
    assert_equal(_why(f, "b", "b1"), _go_b(), "a1 held with its promotion pending")


def _in_turn(var f: Fleet) -> Fleet:
    """`f` with `a1` in its turn of a maintenance run."""
    var marks = Marks()
    _ = marks.in_maintenance.add("a1")
    f.set_marks(marks^)
    return f^


def _members_text(f: Fleet) raises -> String:
    """The members of `a`'s plan as `host:state`, joined by `,`."""
    var view = _view_of_a(f)
    var out = String()
    for i in range(len(view.members)):
        if i > 0:
            out += ","
        out += view.members[i].id.as_str() + ":" + String(view.members[i].state.as_str())
    return out^


def test_a_host_in_its_maintenance_turn_keeps_only_the_place_it_took() raises:
    """Proves: a host in its turn of a maintenance run keeps in `a`'s plan only a place it took: healthy at 2.0 before
    its bake is over, or down at 2.0 while it drains, it is `done` and bakes nothing, so `a` is not live and `b` is
    ordered; a host that failed 2.0 stays `failed`; one at 1.0, which has taken no place, is no member and `a`'s plan
    is not under way. Catches a drain read as a bake or an update still running, which would hold the farm's one live
    rollout for the whole turn, or a place an in-turn host took handed to another host."""
    var cases = List[String]()
    var beats = List[Heartbeat]()
    cases.append("baking")
    beats.append(beat("2.0"))
    cases.append("down while it drains")
    beats.append(unhealthy(beat("2.0")))
    for i in range(len(cases)):
        var f = _in_turn(_farm(beats[i].copy()))
        assert_equal(_members_text(f), "a1:done", cases[i])
        assert_false(_a_live(f), cases[i])
        assert_equal(_why(f, "b", "b1"), _go_b(), cases[i])

    var failed = _in_turn(_farm(_failed("2.0")))
    assert_equal(
        _members_text(failed), "a1:failed", "a failure is the operator's to resolve, turn or no turn"
    )

    var at_one = _in_turn(_farm(beat("1.0")))
    assert_equal(_members_text(at_one), "")
    assert_false(_a_live(at_one))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
