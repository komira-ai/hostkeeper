# =============================================================================
# test_stages.mojo -- the update plan as the decision reads it: the stages a rollout file gives, their sizes over the
# eligible hosts, and the hosts ordered round by round over a fleet of fake hosts at a clock the test sets.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/stages_tests.rs. The Rust `Sim` and `Farm` harnesses are `_Sim` and
# `_Farm` here: no clock is read, the farm's clock is a number of seconds the test moves. `stages.rs` and
# `rollouts.rs` have no tests of their own in their files. The edges of the plan are in test_stages_edge.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Outcome

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.decide_types import Decision, Gate
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.marks import HoldMark, HoldScope, Marks
from hostkeeper_decide.ordered import SMap, pair_key
from hostkeeper_decide.plan import Advance
from hostkeeper_decide.rollouts import Rollout
from hostkeeper_decide.services import ServiceDef, Services, ServicesError
from hostkeeper_decide.stage_types import HostState
from hostkeeper_decide.stages import View
from hostkeeper_decide.testing import (
    beat,
    decide_why,
    desired,
    id,
    last,
    native,
    role,
    unhealthy,
    updating,
)


def _services(bake_beats: Int, extra: String) raises -> Services:
    """The service of these tests: `app` on the role `farm`, which bakes `bake_beats` beats, with `extra` lines of its
    definition."""
    return Services.parse(
        '[[service]]\nname = "app"\nroles = ["farm"]\nbake_beats = ' + String(bake_beats) + "\n" + extra + "\n"
    )


def _app(services: Services) raises -> ServiceDef:
    var found = services.get("app")
    if not found:
        raise Error("the services have no app")
    return found.take()


def _refusal(extra: String) raises -> String:
    """What the rollout file with `extra` in the definition of `app` is refused with; raises when it is accepted."""
    var caught = Optional[String]()
    try:
        _ = Services.parse('[[service]]\nname = "app"\nroles = ["farm"]\n' + extra + "\n")
    except e:
        if e.kind == ServicesError.READ:
            raise Error(extra + ": refused as unreadable")
        caught = Optional[String](e.text)
    if not caught:
        raise Error(extra + ": accepted, not refused")
    return caught.take()


def _want(max_updating: Int, min_up: Int) raises -> Desired:
    """The desired state 2.0 of `app` with `max_updating` and `min_up` of the role `farm`."""
    var out = desired("2.0", 0, 0)
    out.max_updating.set("farm", max_updating)
    out.min_up.set("farm", min_up)
    return out^


def _names(n: Int) -> List[String]:
    """The host names `h01` to `h{n}`, in node-id order."""
    var out = List[String]()
    for i in range(1, n + 1):
        if i < 10:
            out.append("h0" + String(i))
        else:
            out.append("h" + String(i))
    return out^


def _wants(want: Desired) -> SMap[Desired]:
    var out = SMap[Desired]()
    out.put("app", want.copy())
    return out^


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _assert_names(actual: List[String], expected: List[String], label: String) raises:
    assert_equal(len(actual), len(expected), label + ": how many")
    for i in range(len(expected)):
        assert_equal(actual[i], expected[i], label + ": host " + String(i))


def _assert_ints(actual: List[Int], expected: List[Int], label: String) raises:
    assert_equal(len(actual), len(expected), label + ": how many")
    for i in range(len(expected)):
        assert_equal(actual[i], expected[i], label + ": item " + String(i))


def _sizes(extra: String, n: Int) raises -> List[Int]:
    """The hosts of each stage of the plan `extra` gives over `n` eligible hosts."""
    var stages = _app(_services(0, extra)).plan.stages(n)
    var out = List[Int]()
    for i in range(len(stages)):
        out.append(stages[i].hosts)
    return out^


struct _Sim(Copyable, Movable):
    """A host of the farm as the fake updater runs it."""

    var running: String
    var updating: Optional[String]
    """The version it is updating to."""
    var left: Int
    """How many more beats it updates for."""
    var unhealthy: Bool
    var failed: Optional[String]
    """The version it last failed, after its commit."""

    def __init__(out self, running: String):
        self.running = running.copy()
        self.updating = Optional[String]()
        self.left = 0
        self.unhealthy = False
        self.failed = Optional[String]()


struct _Farm(Copyable, Movable):
    """A fleet of fake hosts of `app`, asked one round at a time."""

    var services: Services
    var all: SMap[Desired]
    var fleet: Fleet
    var hosts: SMap[_Sim]
    var takes: Int
    """How many beats an ordered host spends updating."""
    var at: Int

    def __init__(out self, var services: Services, want: Desired, hosts: List[String]):
        self.services = services^
        self.all = _wants(want)
        self.fleet = Fleet(0, QUIET_START)
        self.hosts = SMap[_Sim]()
        for i in range(len(hosts)):
            self.hosts.put(hosts[i], _Sim("1.0"))
        self.takes = 1
        self.at = 100

    def heard(mut self) raises:
        """The farm once every host has beaten, as a coordinator past its quiet start has heard them."""
        var hosts = self.hosts.keys()
        for i in range(len(hosts)):
            self.beat_of(hosts[i])

    def beat_of(mut self, host: String) raises:
        """One heartbeat of `host` at the farm's clock, as it runs now."""
        var found = self.hosts.get(host)
        if not found:
            raise Error("no host " + host)
        var sim = found.take()
        if sim.updating:
            var target = sim.updating.take()
            if sim.left == 0:
                sim.running = target^
            else:
                sim.updating = Optional[String](target^)
                sim.left -= 1
        var b = beat(sim.running)
        if sim.updating:
            b = updating(b^, sim.updating.value())
        if sim.failed:
            b = last(b^, sim.failed.value(), Outcome.FAILED)
        if sim.unhealthy:
            b = unhealthy(b^)
        self.fleet.record_in("app", id(host), role("farm"), b^, self.at)
        self.hosts.put(host, sim^)

    def why(self, host: String) raises -> Decision:
        return decide_why(self.services, self.all, "app", self.fleet, id(host), self.at)

    def ask(mut self, host: String) raises -> Decision:
        """Asks `host` after its beat, and notes an order as the coordinator does."""
        self.beat_of(host)
        var decision = self.why(host)
        if decision.kind == Decision.UPDATE:
            var ordered = decision.version.value().copy()
            self.fleet.order("app", id(host), ordered.copy(), self.at)
            var found = self.hosts.get(host)
            var sim = found.take()
            sim.updating = Optional[String](ordered.as_str())
            sim.left = self.takes
            self.hosts.put(host, sim^)
        return decision^

    def round(mut self) raises -> List[String]:
        """One round ten seconds after the last: every host beats and is asked, in node-id order; the hosts ordered."""
        self.at += 10
        var hosts = self.hosts.keys()
        var ordered = List[String]()
        for i in range(len(hosts)):
            var decision = self.ask(hosts[i])
            if decision.kind == Decision.UPDATE:
                ordered.append(hosts[i])
        return ordered^

    def view(self) raises -> View:
        """The plan as the decision reads it now."""
        return View.effective(
            _app(self.services), self.all.value_at(0), Optional[Rollout](), native(self.fleet, self.all), self.at
        )

    def not_up(self) -> Int:
        """The hosts that are not up for `app` now: updating, ordered or unhealthy."""
        var count = 0
        var entries = self.fleet.hosts_of("app")
        for i in range(len(entries)):
            if entries[i].host.is_live(self.at) and not self.fleet.is_up("app", entries[i].id, entries[i].host, self.at):
                count += 1
        return count

    def running(self, version: String) -> Int:
        var count = 0
        for i in range(len(self.hosts)):
            if self.hosts.value_at(i).running == version:
                count += 1
        return count

    def edit(mut self, host: String, unhealthy: Bool, updating_cleared: Bool, failed: String) raises:
        """Changes the fake host `host`: marks it unhealthy, ends its update, and sets the version it last failed (an
        empty text leaves it as it was)."""
        var found = self.hosts.get(host)
        var sim = found.take()
        if unhealthy:
            sim.unhealthy = True
        if updating_cleared:
            sim.updating = Optional[String]()
        if failed.byte_length() > 0:
            sim.failed = Optional[String](failed)
        self.hosts.put(host, sim^)


def _farm(var services: Services, want: Desired, hosts: List[String]) raises -> _Farm:
    """A farm of `hosts` running 1.0, every one of them heard once."""
    var out = _Farm(services^, want, hosts)
    out.heard()
    return out^


def _check_plan(extra: String, percents: List[Int], advances: List[Advance]) raises:
    """The stages of the definition with `extra` are the percents `percents` (below 0: the canary's stage of hosts),
    each entered as `advances` says."""
    var defs = _app(_services(0, extra)).plan.defs()
    assert_equal(len(defs), len(percents), extra)
    for i in range(len(defs)):
        if percents[i] < 0:
            assert_false(defs[i].share.is_percent, extra + ": a canary is no percent")
        else:
            assert_true(defs[i].share.is_percent, extra + ": a percent")
            assert_equal(defs[i].share.value, percents[i], extra)
        assert_true(defs[i].advance == advances[i], extra + ": how it is entered")


def _listed(upto: Int) -> String:
    """The `stages` key of the percents 1 to `upto` - 1 and 100."""
    var rising = String()
    for p in range(1, upto):
        rising += String(p) + ", "
    return "stages = [" + rising + "100]"


def _orders(extra: String) raises -> List[List[String]]:
    """The hosts ordered in each of twelve rounds over 8 hosts of the definition with `extra`."""
    var farm = _farm(_services(1, extra), _want(8, 0), _names(8))
    var out = List[List[String]]()
    for _ in range(12):
        out.append(farm.round())
    return out^


def _assert_same(a: List[List[String]], b: List[List[String]], label: String) raises:
    assert_equal(len(a), len(b), label)
    for i in range(len(a)):
        _assert_names(a[i], b[i], label + ": round " + String(i))


def test_the_stages_of_the_rollout_file_and_the_default() raises:
    """Proves: a plan of percents is read with the stages it says, a table stage with how it is entered, and a
    definition with none has the default plan, 1, 10, 50 and 100, each entered by itself. A stage of the canary is
    not a percent."""

    _check_plan(
        "",
        [1, 10, 50, 100],
        [Advance.AUTO, Advance.AUTO, Advance.AUTO, Advance.AUTO],
    )
    _check_plan(
        'stages = [5, { percent = 20, advance = "manual" }, { percent = 100 }]',
        [5, 20, 100],
        [Advance.AUTO, Advance.MANUAL, Advance.AUTO],
    )
    _check_plan("stages = [100]", [100], [Advance.AUTO])
    _check_plan(
        "canary = { count = 3 }\nstages = [50, 100]",
        [-1, 50, 100],
        [Advance.AUTO, Advance.AUTO, Advance.AUTO],
    )


def test_sixteen_stages_are_accepted_and_seventeen_refused() raises:
    """Proves: the longest plan is 16 stages: sixteen percents, 1 to 15 and 100, are accepted and give sixteen stages
    over 100 hosts, and seventeen are refused naming the limit. Catches: a limit off by one in either direction."""

    var plan = _app(_services(0, _listed(16))).plan.copy()
    assert_equal(len(plan.defs()), 16)
    var stages = plan.stages(100)
    var want = List[Int]()
    for p in range(1, 16):
        want.append(p)
    want.append(100)
    assert_equal(len(stages), len(want))
    for i in range(len(want)):
        assert_equal(stages[i].hosts, want[i], "stage " + String(i))
    assert_equal(_refusal(_listed(17)), "app: stages lists 1 to 16 stages")


def test_a_plan_that_cannot_roll_is_refused() raises:
    """Proves: a plan that cannot roll is refused, naming the service and what is wrong: no stage, too many, a percent
    of 0 or over 100, percents that do not rise, a last stage short of 100, a stage that is neither a percent nor a
    table of one, a table with a key it does not know, and an `advance` that is neither `auto` nor `manual`."""
    var many = String()
    for p in range(1, 17):
        many += String(p) + ", "
    var prefixed = "stages = [" + many + "100]"
    many = prefixed^
    var rises = "app: stages are percents from 1 to 100 that rise"
    var extras = List[String]()
    var whys = List[String]()
    extras.append("stages = []")
    whys.append("app: stages lists 1 to 16 stages")
    extras.append(many)
    whys.append("app: stages lists 1 to 16 stages")
    extras.append("stages = [0, 100]")
    whys.append(rises)
    extras.append("stages = [50, 101]")
    whys.append(rises)
    extras.append("stages = [50, 50, 100]")
    whys.append(rises)
    extras.append("stages = [60, 10, 100]")
    whys.append(rises)
    extras.append("stages = [10, 50]")
    whys.append("app: the last stage is 100")
    for i in range(len(extras)):
        assert_equal(_refusal(extras[i]), whys[i], extras[i])
    var shape = 'app: a stage is a percent, 10, or a table, { percent = 10, advance = "auto" } or "manual"'
    var shaped = List[String]()
    shaped.append('stages = ["half", 100]')
    shaped.append("stages = [{ percent = 50, hosts = 3 }, 100]")
    shaped.append('stages = [{ percent = 50, advance = "later" }, 100]')
    shaped.append("stages = [-5, 100]")
    for i in range(len(shaped)):
        assert_equal(_refusal(shaped[i]), shape, shaped[i])
    assert_true("invalid type" in _refusal("stages = 100"), "not a list")


def test_the_stage_sizes_over_the_eligible_hosts() raises:
    """Proves: a stage holds the ceiling of its percent of the eligible hosts, at least one and at least the stage
    before, and stages of the same size collapse: on 8 hosts the default plan is 1, 4 and 8; on 100 hosts 1, 10, 50
    and 100; on 1 host one stage; on none, no stage. A canary of 3 on 8 hosts is the stage of 3 before 50 and 100
    percent: 3, 4 and 8."""
    _assert_ints(_sizes("", 8), [1, 4, 8], "default on 8")
    _assert_ints(_sizes("", 100), [1, 10, 50, 100], "default on 100")
    _assert_ints(_sizes("", 2), [1, 2], "default on 2")
    _assert_ints(_sizes("", 6), [1, 3, 6], "default on 6")
    _assert_ints(_sizes("", 1), [1], "default on 1")
    _assert_ints(_sizes("", 0), List[Int](), "default on 0")
    _assert_ints(_sizes("canary = { count = 3 }", 8), [3, 4, 8], "canary of 3 on 8")
    _assert_ints(_sizes("stages = [30, 50, 100]", 8), [3, 4, 8], "30, 50, 100 on 8")
    _assert_ints(_sizes("canary = { count = 20 }", 8), [8], "canary of 20 on 8")


def test_a_manual_stage_folded_into_the_one_before_holds_the_next() raises:
    """Proves: a manual stage that comes out the size of the stage before it adds no host and is folded into it, and
    the next stage that adds hosts waits for the operator instead; a manual stage that adds hosts is manual itself;
    the stages entered by entering a collapsed stage are all those folded into it."""
    var plan = _app(
        _services(0, 'stages = [1, { percent = 10, advance = "manual" }, 50, 100]')
    ).plan.copy()
    var on_8 = plan.stages(8)
    assert_equal(len(on_8), 3, "on 8 hosts the 10 percent stage adds none: the 50 percent stage waits")
    var hosts_8: List[Int] = [1, 4, 8]
    var advances_8: List[Advance] = [Advance.AUTO, Advance.MANUAL, Advance.AUTO]
    var through_8: List[Int] = [2, 3, 4]
    for i in range(3):
        assert_equal(on_8[i].hosts, hosts_8[i], "on 8: hosts of stage " + String(i))
        assert_true(on_8[i].advance == advances_8[i], "on 8: advance of stage " + String(i))
        assert_equal(on_8[i].through, through_8[i], "on 8: through of stage " + String(i))
    var on_100 = plan.stages(100)
    var hosts_100: List[Int] = [1, 10, 50, 100]
    var advances_100: List[Advance] = [Advance.AUTO, Advance.MANUAL, Advance.AUTO, Advance.AUTO]
    assert_equal(len(on_100), 4)
    for i in range(4):
        assert_equal(on_100[i].hosts, hosts_100[i], "on 100: hosts of stage " + String(i))
        assert_true(on_100[i].advance == advances_100[i], "on 100: advance of stage " + String(i))


def test_eight_hosts_roll_by_one_then_three_then_four_each_stage_after_the_bake() raises:
    """Proves (8 hosts, the default plan): the stages are 1, 4 and 8; no host of the second stage is ordered before
    the first stage's host has baked; then the 3 hosts new in the second stage are ordered in the same round, and the 4
    of the third once those have baked. Catches: a next stage started before the bake of the one before, and a
    stage's hosts ordered one at a time."""
    var farm = _farm(_services(2, ""), _want(8, 0), _names(8))
    _assert_names(farm.round(), _strings("h01"), "the first stage holds one host")
    var view = farm.view()
    assert_equal(len(view.stages), 3)
    assert_equal(view.stages[0].hosts, 1)
    assert_equal(view.stages[1].hosts, 4)
    assert_equal(view.stages[2].hosts, 8)
    # h01 updates, then beats healthy at 2.0 twice: until then no host of stage 2 is ordered.
    _assert_names(farm.round(), List[String](), "h01 is updating")
    assert_equal(farm.why("h02"), Decision.gate(Gate.STAGE_WAIT))
    _assert_names(farm.round(), List[String](), "h01 runs 2.0 and has beaten once")
    assert_equal(farm.why("h02"), Decision.gate(Gate.BAKING))
    assert_equal(farm.view().current, 1)
    _assert_names(farm.round(), _strings("h02", "h03", "h04"), "h01 baked: the second stage at once")
    assert_equal(farm.view().current, 2)
    assert_equal(farm.why("h05"), Decision.gate(Gate.STAGE_WAIT))
    _assert_names(farm.round(), List[String](), "the second stage updates")
    _assert_names(farm.round(), List[String](), "the second stage has beaten once")
    _assert_names(farm.round(), _strings("h05", "h06", "h07", "h08"), "the second stage baked: the third")
    for _ in range(3):
        _ = farm.round()
    assert_equal(farm.running("2.0"), 8)
    assert_true(farm.view().finished())


def test_a_hundred_hosts_roll_by_the_default_plan_capped_by_max_updating() raises:
    """Proves (100 hosts, the default plan): the stages are 1, 10, 50 and 100, and inside a stage no more hosts hold an
    update slot at once than the role's `max_updating`, 4: the 9 hosts new in the second stage go 4, 4 and 1, each set
    once the set before has finished. Catches: a stage that orders all its new hosts past `max_updating`."""
    var farm = _farm(_services(0, ""), _want(4, 0), _names(100))
    _ = farm.round()
    var view = farm.view()
    assert_equal(len(view.stages), 4)
    assert_equal(view.stages[0].hosts, 1)
    assert_equal(view.stages[1].hosts, 10)
    assert_equal(view.stages[2].hosts, 50)
    assert_equal(view.stages[3].hosts, 100)
    var per_round = List[Int]()
    for _ in range(30):
        if farm.running("2.0") >= 10:
            break
        per_round.append(len(farm.round()))
        assert_true(farm.not_up() <= 4, "at most max_updating hosts updating: " + String(farm.not_up()))
    assert_true(farm.running("2.0") >= 10, "the first two stages did not roll within 30 rounds")
    # h01 updates, then the 9 go 4, 4 and 1, each set once the set before runs 2.0; the beat that ends the bake of the
    # tenth enters the third stage, whose first 4 go that round.
    _assert_ints(per_round, [0, 4, 0, 4, 0, 1, 0, 4], "ordered per round")
    assert_equal(farm.why("h99"), Decision.gate(Gate.NO_SLOT), "the third stage is entered")
    var most = 0
    for _ in range(100):
        if farm.running("2.0") >= 100:
            break
        var ordered = len(farm.round())
        most = max(most, ordered)
        assert_true(farm.not_up() <= 4)
    assert_equal(farm.running("2.0"), 100, "the roll did not finish within 100 more rounds")
    assert_equal(most, 4)


def test_min_up_holds_the_hosts_updating_or_unhealthy_to_live_less_min_up() raises:
    """Proves: with `min_up = 6` of 8 live hosts of the role, never more than 2 hosts are updating or unhealthy at
    once, and a host whose order would leave fewer up is told `below_min_up`; the roll still finishes. Catches:
    `min_up` unread, or counted without the hosts that are unhealthy."""
    var farm = _farm(_services(0, "stages = [100]"), _want(8, 6), _names(8))
    farm.takes = 2
    var held = False
    for _ in range(40):
        _ = farm.round()
        assert_true(farm.not_up() <= 2, String(farm.not_up()) + " hosts down")
        if farm.not_up() == 2:
            var hosts = farm.hosts.keys()
            for i in range(len(hosts)):
                var sim = farm.hosts.value_at(i)
                if sim.running == "1.0" and not Bool(sim.updating) and farm.why(hosts[i]) == Decision.gate(Gate.BELOW_MIN_UP):
                    held = True
    assert_true(held, "a host waited on below_min_up")
    assert_equal(farm.running("2.0"), 8)
    # An unhealthy host counts as not up: with h08 sick, one order leaves 6 up and a second would leave 5. Ordering h08
    # itself leaves the up count as it is, so it goes too.
    var sick = _farm(_services(0, "stages = [100]"), _want(8, 6), _names(8))
    sick.edit("h08", True, False, "")
    sick.heard()
    _assert_names(sick.round(), _strings("h01", "h08"), "the first round")
    assert_equal(sick.not_up(), 2)
    assert_equal(sick.why("h02"), Decision.gate(Gate.BELOW_MIN_UP))


def test_the_eligible_hosts_change_mid_stage() raises:
    """Proves: a host excluded mid-stage no longer counts towards the stage (its place goes to the next host to ask)
    nor towards the eligible hosts; a host newly assigned mid-plan is counted at once, and joins the current stage at
    the size the stage has with it. Catches: a plan that keeps counting a host it no longer orders, so the stage waits
    forever."""
    var farm = _farm(_services(0, ""), _want(8, 0), _names(8))
    _ = farm.round()
    _ = farm.round()
    _assert_names(farm.round(), _strings("h02", "h03", "h04"), "stage 2 of 4 hosts")
    # h03 is excluded mid-update: the stage counts 3 hosts started and has a place again.
    var marks = Marks()
    _ = marks.excluded.add(pair_key("app", "h03"))
    farm.fleet.set_marks(marks^)
    var view = farm.view()
    assert_equal(len(view.members), 7)
    for i in range(len(view.members)):
        assert_true(view.members[i].id.as_str() != "h03", "h03 is no member")
    assert_equal(len(view.stages), 3)
    assert_equal(view.stages[0].hosts, 1)
    assert_equal(view.stages[1].hosts, 4)
    assert_equal(view.stages[2].hosts, 7)
    _assert_names(farm.round(), _strings("h05"), "h05 takes h03's place")
    # Two hosts are assigned: h09 makes 8 eligible and the stage of 50 percent still 4; h10 makes 9 and the stage 5, a
    # place h10 itself takes as it asks.
    farm.hosts.put("h09", _Sim("1.0"))
    farm.hosts.put("h10", _Sim("1.0"))
    _assert_names(farm.round(), _strings("h10"), "h10 takes the new place")
    assert_equal(farm.view().size(), 5)


def test_the_canary_form_gives_the_same_orders_as_the_equivalent_stages() raises:
    """Proves: `canary = { count = 3 }` gives the same orders, round by round, as the same plan written as stages,
    `stages = [30, 50, 100]`, on 8 hosts; and so does a canary of one with the default plan as the default plan alone.
    Catches: a canary read as anything but a first stage of its hosts."""

    var canary = _orders("canary = { count = 3 }")
    _assert_same(canary, _orders("stages = [30, 50, 100]"), "the canary as stages")
    _assert_names(canary[0], _strings("h01", "h02", "h03"), "the canary's first round")
    _assert_same(_orders("canary = { count = 1 }"), _orders(""), "a canary of one as the default plan")


def test_a_failed_host_holds_the_next_stage_until_it_is_resolved() raises:
    """Proves: a host that failed the desired version below the rollback threshold leaves the rest of its stage going,
    but holds the next stage (`stage_failed`) until it is resolved: once an operator holds it, the plan no longer counts
    it and the stage takes another host."""
    var farm = _farm(_services(0, ""), _want(8, 0), _names(8))
    _ = farm.round()
    _ = farm.round()
    _assert_names(farm.round(), _strings("h02", "h03", "h04"), "stage 2")
    # h03 fails 2.0 and stays on 1.0; h02 and h04 finish.
    farm.edit("h03", False, True, "2.0")
    _ = farm.round()
    _ = farm.round()
    assert_equal(farm.why("h05"), Decision.gate(Gate.STAGE_FAILED))
    var view = farm.view()
    var state = HostState.WAITING
    var found = False
    for i in range(len(view.members)):
        if view.members[i].id.as_str() == "h03":
            state = view.members[i].state
            found = True
    assert_true(found, "h03 is a member")
    assert_true(state == HostState.FAILED, "h03 failed")
    var marks = Marks()
    var hold = HoldMark("app", HoldScope.host("h03"))
    hold.reason = "bad disk"
    hold.by = "operator"
    hold.at_unix = 0
    marks.holds.append(hold^)
    farm.fleet.set_marks(marks^)
    _assert_names(farm.round(), _strings("h05"), "the stage takes h05 in h03's place")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
