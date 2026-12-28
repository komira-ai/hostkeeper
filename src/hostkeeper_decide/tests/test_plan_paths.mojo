# =============================================================================
# test_plan_paths.mojo -- the paths of the update plan and of the rules around it that the other tests of the plan
# leave out: a paused plan, a plan not entered, the waits of a plan, a host ordered that has not been heard, the hosts
# the plan cannot order, the agent that installed its own release, and the services queued at one place.
# =============================================================================
#
# New behaviour tests of crates/hostkeeper-coordinator/src/stages.rs (`View::effective`, `size`, `wait`, `state_of`,
# `slots_full`, `gate`), orderable.rs (`held`, `can_order`), queue.rs (`ahead_of`) and decide.rs (`consider`), each
# derived from the Rust code on main (the file and line are in the docstring of the test), and the port of
# `an_agent_that_installed_its_release_without_running_it_waits_for_the_next` and
# `a_verdict_of_another_release_or_no_success_does_not_hold_an_old_daemon` of agent_service_tests.rs for the decision
# alone (those tests run a `Coordinator` rig; the decision they reach is asked here over a fleet built by hand). The
# tests that read the plan of a host group build the package `web` of the group `build` as test_failed_ceiling.mojo
# does. The clock is the number of seconds `NOW`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import (
    Agent,
    AgentName,
    Class,
    DeferredReport,
    Health,
    Heartbeat,
    LocalHalt,
    ORDER_FEATURE,
    Outcome,
    Phase,
    Platform,
    Token,
    UpdateResult,
    Version,
)

from hostkeeper_decide.assignment import ServiceAssignments
from hostkeeper_decide.cluster import ClusterEntry
from hostkeeper_decide.consts import HEARTBEAT_V2, INSTALL_FEATURE, MAX_COUNT, QUIET_START, TARGET_FEATURE
from hostkeeper_decide.decide import decide_why as raw_why
from hostkeeper_decide.decide_types import Decision, Gate, Skip
from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.marks import Marks
from hostkeeper_decide.orderable import can_order
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.picks_state import Heard
from hostkeeper_decide.plan import Advance, Plan, Share, StageDef
from hostkeeper_decide.queue import ahead_of
from hostkeeper_decide.rollouts import Pause, Rollout
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import FailThreshold, FailedHosts, GroupName, GroupScope
from hostkeeper_decide.stage_gate import gate
from hostkeeper_decide.stage_types import HostState, Wait
from hostkeeper_decide.stages import View, current, no_slot
from hostkeeper_decide.testing import (
    beat,
    decide_why,
    desired,
    id,
    kbf_services,
    last,
    native,
    role,
    version,
)

comptime NOW: Int = 2_010


# ---- the service `app` of the role `farm` -----------------------------------------------------------


def _services(extra: String) raises -> Services:
    return Services.parse('[[service]]\nname = "app"\nroles = ["farm"]\n' + extra + "\n")


def _app(services: Services) raises -> ServiceDef:
    var found = services.get("app")
    if not found:
        raise Error("the services have no app")
    return found.take()


def _want(max_updating: Int, min_up: Int) raises -> Desired:
    """The desired state 2.0 of `app` with `max_updating` and `min_up` of the role `farm`."""
    var out = desired("2.0", 0, 0)
    out.max_updating.set("farm", max_updating)
    out.min_up.set("farm", min_up)
    return out^


def _repeat(running: String, n: Int) -> List[String]:
    var out = List[String]()
    for _ in range(n):
        out.append(running)
    return out^


def _host(i: Int) -> String:
    """The name of the `i`th host, from 0: `h01`, `h02`, ..."""
    if i + 1 < 10:
        return "h0" + String(i + 1)
    return "h" + String(i + 1)


def _fleet_at(started: Int, running: List[String]) raises -> Fleet:
    """A fleet started at `started` whose hosts `h01`.. of `app` run what `running` says, healthy, heard at `NOW`."""
    var out = Fleet(started, QUIET_START)
    for i in range(len(running)):
        out.record_in("app", id(_host(i)), role("farm"), beat(running[i]), NOW)
    return out^


def _fleet(running: List[String]) raises -> Fleet:
    return _fleet_at(0, running)


def _wants(w: Desired) -> SMap[Desired]:
    var out = SMap[Desired]()
    out.put("app", w.copy())
    return out^


def _n(f: Fleet, w: Desired) raises -> Fleet:
    """`f` as the hosts of `native` for `w`."""
    return native(f, _wants(w))


def _why(s: Services, w: Desired, f: Fleet, host: String) raises -> Decision:
    return decide_why(s, _wants(w), "app", f, id(host), NOW)


def _paused_marks() raises -> Marks:
    """The marks of a plan an operator paused, at the first stage of the plan not entered."""
    var kept = Rollout()
    kept.version = Optional[Version](version("2.0"))
    kept.entered = 0
    kept.paused = Optional[Pause](Pause(String("alice"), String("a freeze")))
    var marks = Marks()
    marks.rollouts.put("app", kept^)
    return marks^


def _kept_unentered() raises -> Rollout:
    """The position of a plan that has entered no stage of 2.0."""
    var kept = Rollout()
    kept.version = Optional[Version](version("2.0"))
    kept.entered = 0
    return kept^


# ---- a plan that does not move ----------------------------------------------------------------------


def test_a_plan_enters_no_stage_while_it_is_paused_or_the_coordinator_is_quiet() raises:
    """stages.rs:388-403 `View::effective`, stages.rs:476-482 `size`: a plan whose position has entered nothing enters
    its first stage by itself; while an operator has paused it, or while the coordinator is quiet, it enters none,
    and a plan that has entered none holds no place. Catches a paused plan or a quiet start that still enters a
    stage."""
    var s = _services("")
    var def_ = _app(s)
    var w = _want(10, 0)
    var open = View.effective(
        def_, w, Optional[Rollout](_kept_unentered()), _n(_fleet(_repeat("1.0", 3)), w), NOW
    )
    assert_equal(open.current, 1, "the first stage is entered")
    assert_equal(open.size(), 1, "and holds a host of three")
    var paused_kept = _kept_unentered()
    paused_kept.paused = Optional[Pause](Pause(String("alice"), String("a freeze")))
    var paused = View.effective(
        def_, w, Optional[Rollout](paused_kept^), _n(_fleet(_repeat("1.0", 3)), w), NOW
    )
    assert_equal(paused.current, 0, "a paused plan enters none")
    assert_equal(paused.size(), 0, "and holds no place")
    assert_true(Bool(paused.paused))
    var quiet = View.effective(
        def_, w, Optional[Rollout](_kept_unentered()), _n(_fleet_at(NOW, _repeat("1.0", 3)), w), NOW
    )
    assert_equal(quiet.current, 0, "a coordinator that started a moment ago enters none")
    assert_equal(quiet.size(), 0)
    assert_false(Bool(quiet.paused))


def test_a_paused_plan_holds_every_host_and_says_it_is_paused() raises:
    """stages.rs:550-552 `View::wait`, stages.rs:825-827 `gate`: a plan an operator paused holds every host of the
    service: the decision is `paused`, and the plan's wait is `Paused`. Catches a pause that holds no host, or one that
    the status does not name."""
    var s = _services("")
    var def_ = _app(s)
    var w = _want(10, 0)
    var f = _fleet(_repeat("1.0", 3))
    f.set_marks(_paused_marks())
    assert_equal(_why(s, w, f, "h01"), Decision.gate(Gate.PAUSED))
    assert_equal(_why(s, w, f, "h03"), Decision.gate(Gate.PAUSED))
    var nf = _n(f, w)
    var view = current(def_, w, nf, NOW)
    var waiting = view.wait(def_, w, nf, NOW)
    assert_true(Bool(waiting))
    assert_true(waiting.value() == Wait.PAUSED)


def test_a_plan_that_has_entered_no_stage_waits_for_an_advance() raises:
    """stages.rs:476-482,556-558: a plan whose first stage waits for an operator's Advance has entered none: it holds no
    place (`size` and `free` are 0), its wait is `ManualAdvance`, and a host asking is told `advance_wait`. Catches a
    plan that orders a host of a stage nobody entered."""
    var s = _services('stages = [{ percent = 100, advance = "manual" }]')
    var def_ = _app(s)
    var w = _want(10, 0)
    var nf = _n(_fleet(_repeat("1.0", 3)), w)
    var view = current(def_, w, nf, NOW)
    assert_equal(view.current, 0)
    assert_equal(view.size(), 0)
    assert_equal(view.free(), 0)
    var waiting = view.wait(def_, w, nf, NOW)
    assert_true(waiting.value() == Wait.MANUAL_ADVANCE)
    assert_equal(_why(s, w, _fleet(_repeat("1.0", 3)), "h01"), Decision.gate(Gate.ADVANCE_WAIT))


def test_a_host_that_would_leave_too_few_up_makes_the_plan_wait_below_min_up() raises:
    """stages.rs:569-571 `View::wait`: with a free place, the next host to order that would leave fewer hosts of its
    role up than `min_up` makes the plan wait `BelowMinUp` (three hosts up of three, `min_up` 3); with `min_up` 0
    the same plan waits for nothing. Catches a `min_up` read by the decision and not by the status of the plan."""
    var s = _services("stages = [100]")
    var def_ = _app(s)
    var held = _want(3, 3)
    var nf = _n(_fleet(_repeat("1.0", 3)), held)
    var view = current(def_, held, nf, NOW)
    assert_equal(view.free(), 3)
    var waiting = view.wait(def_, held, nf, NOW)
    assert_true(waiting.value() == Wait.BELOW_MIN_UP)
    assert_equal(_why(s, held, _fleet(_repeat("1.0", 3)), "h01"), Decision.gate(Gate.BELOW_MIN_UP))
    var free = _want(3, 0)
    var open_view = current(def_, free, _n(_fleet(_repeat("1.0", 3)), free), NOW)
    assert_false(Bool(open_view.wait(def_, free, _n(_fleet(_repeat("1.0", 3)), free), NOW)))


def _declining(declined: Int, plain: Int) raises -> Fleet:
    """`declined` hosts that declined the update to 2.0 for 300 seconds, then `plain` hosts that did not, all of `app`
    at 1.0 and heard at `NOW`."""
    var out = Fleet(0, QUIET_START)
    for i in range(declined + plain):
        var b = beat("1.0")
        if i < declined:
            b.deferred = Optional[DeferredReport](
                DeferredReport(version("2.0"), Token.parse("drain_bound").value().copy(), 300)
            )
        out.record_in("app", id(_host(i)), role("farm"), b^, NOW)
    return out^


def test_hosts_that_all_declined_leave_the_stage_deferring() raises:
    """stages.rs:575-577 `View::wait`: when every host left to order declined the update and none runs one, the plan
    waits `Deferring`: the places of the stage are free and nobody can take them, and no host is under way; with one
    host that did not decline, the plan has a host to order and waits for nothing. Catches a plan that reports itself as
    baking, or one that waits for hosts that never ask."""
    var s = _services("stages = [100]")
    var def_ = _app(s)
    var w = _want(10, 0)
    var declined = _n(_declining(3, 0), w)
    var view = current(def_, w, declined, NOW)
    assert_equal(len(view.members), 3)
    for i in range(len(view.members)):
        assert_true(view.members[i].deferring, view.members[i].id.as_str())
    assert_false(view.under_way())
    var waiting = view.wait(def_, w, declined, NOW)
    assert_true(waiting.value() == Wait.DEFERRING)
    var mixed = _n(_declining(2, 1), w)
    var some = current(def_, w, mixed, NOW)
    assert_false(Bool(some.wait(def_, w, mixed, NOW)))


# ---- a plan of a host group -------------------------------------------------------------------------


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


def _web() raises -> ServiceDef:
    """The package `web` of the group `build`, in one stage of every host, that goes on past its failed hosts."""
    var def_ = ServiceDef("web", ["build"])
    var stages = List[StageDef]()
    stages.append(StageDef(Share.percent(100), Advance.AUTO))
    def_.plan = Plan.of_defs(stages^)
    def_.scope = Optional[GroupScope](
        GroupScope(GroupName.parse("build"), Optional[Int](), MAX_COUNT, FailedHosts.CONTINUE, False)
    )
    def_.rollback_after_failed = FailThreshold.default()
    return def_^


def _web_want() raises -> Desired:
    return Desired(version("2.0"), RoleLimits.max_updating_default(), RoleLimits())


def _web_fleet(failed: List[String], done: List[String]) raises -> Fleet:
    """Six hosts `b1`.. of the group that run 1.0: those of `failed` failed 2.0 (and cannot clear it), those of `done`
    run 2.0."""
    var f = Fleet(0, QUIET_START)
    for i in range(6):
        var name = String("b") + String(i + 1)
        var heartbeat = beat("1.0")
        for j in range(len(done)):
            if done[j] == name:
                heartbeat = beat("2.0")
        for j in range(len(failed)):
            if failed[j] == name:
                heartbeat.last_update = Optional[UpdateResult](_invalid())
        f.record_named_in("web", id(name), "build", heartbeat^, NOW)
    var wants = SMap[Desired]()
    wants.put("web", _web_want())
    return native(f, wants)


def test_a_last_stage_done_but_for_a_failed_host_below_the_ceiling_waits_for_nothing() raises:
    """stages.rs:559-561 `View::wait`: a plan that goes on past its failed hosts and has every host done or failed in
    its last stage, with fewer failed than its ceiling, has nothing left to wait for (no stage follows): the wait is
    none, though the plan is not finished. Catches a stage waiting for an Advance when no stage is left."""
    var def_ = _web()
    var want = _web_want()
    var failed: List[String] = ["b1"]
    var done: List[String] = ["b2", "b3", "b4", "b5", "b6"]
    var f = _web_fleet(failed, done)
    var view = current(def_, want, f, NOW)
    assert_equal(view.current, 1)
    assert_equal(view.failed(), 1)
    assert_true(view.stage_done())
    assert_false(view.finished())
    assert_false(Bool(view.next()))
    assert_false(Bool(view.wait(def_, want, f, NOW)))


def test_a_plan_at_its_ceiling_of_failed_hosts_holds_every_host_it_has_not_ordered() raises:
    """stages.rs:828-830 `gate`: a plan that goes on past its failed hosts stops once as many have failed as its ceiling
    (25 percent of six hosts, and at least two, is 2): a host that was not ordered is told `stage_failed`, though a
    place is free; below the ceiling the same host is not held. Catches a plan that goes on ordering hosts past its
    ceiling."""
    var def_ = _web()
    var want = _web_want()
    var wants = SMap[Desired]()
    wants.put("web", want.copy())
    var two: List[String] = ["b1", "b2"]
    var at = _web_fleet(two, List[String]())
    assert_true(current(def_, want, at, NOW).at_ceiling())
    assert_equal(gate(kbf_services(), wants, def_, want, at, id("b3"), NOW).value(), Gate.STAGE_FAILED)
    var one: List[String] = ["b1"]
    var below = _web_fleet(one, List[String]())
    assert_false(current(def_, want, below, NOW).at_ceiling())
    assert_false(Bool(gate(kbf_services(), wants, def_, want, below, id("b3"), NOW)))


# ---- a host ordered that the service has not heard --------------------------------------------------


def _with_install_ordered(w: Desired) raises -> Fleet:
    """`h01` runs `app` at 1.0, and `h02`, a daemon that lists every service it runs and takes installs, has been
    ordered the install of `app` and has sent no heartbeat that lists it."""
    var nf = _n(_fleet(_repeat("1.0", 1)), w)
    var node = Node(String("farm"), Platform.LINUX_X86_64, NOW)
    node.features.append(String(HEARTBEAT_V2))
    node.features.append(String(INSTALL_FEATURE))
    node.features.append(String(TARGET_FEATURE))
    nf.note_node(id("h02"), node^)
    var no_services = SMap[String]()
    var said = Heard.of(["apt"], no_services^)
    nf.picks.hear("h02", said.take())
    nf.order("app", id("h02"), version("2.0"), NOW)
    return nf^


def test_a_host_ordered_the_install_before_it_is_heard_is_updating_and_holds_a_slot() raises:
    """stages.rs:659-664 `state_of`, stages.rs:787-791 `slots_full`: a host the service has no heartbeat of whose order
    holds is a member of the plan, `Updating`, and one of the hosts that hold a slot of its role (`ordered_unseen_in`):
    with `max_updating` 1 the other host of the role is told `no_slot`, with 2 it is ordered the update. Catches an
    install ordered to a host that takes no slot, which lets the whole role update at once."""
    var s = _services("stages = [100]")
    var def_ = _app(s)
    var one = _want(1, 0)
    var f = _with_install_ordered(one)
    var view = current(def_, one, f, NOW)
    assert_equal(len(view.members), 2)
    var found = False
    for i in range(len(view.members)):
        if view.members[i].id == id("h02"):
            found = True
            assert_true(view.members[i].state == HostState.UPDATING)
    assert_true(found, "h02 is a member of the plan")
    assert_equal(view.started_count(), 1)
    assert_true(no_slot(def_, one, f, id("h01"), NOW))
    var wants = SMap[Desired]()
    wants.put("app", one.copy())
    assert_equal(raw_why(s, wants, "app", f, id("h01"), NOW), Decision.gate(Gate.NO_SLOT))
    var two = _want(2, 0)
    var wider = _with_install_ordered(two)
    assert_false(no_slot(def_, two, wider, id("h01"), NOW))
    var wide_wants = SMap[Desired]()
    wide_wants.put("app", two.copy())
    assert_equal(raw_why(s, wide_wants, "app", wider, id("h01"), NOW), Decision.update(version("2.0")))


# ---- the hosts a plan can order ---------------------------------------------------------------------


def test_a_plan_whose_hosts_left_to_order_all_declined_has_nothing_to_order() raises:
    """orderable.rs:85-86 `can_order`: a member that has not started and is deferring is not one left to order: a plan
    of hosts that all declined has nothing to order now, and one with a host that did not decline has. Catches a
    plan of hosts that wait out a deferral that takes a place in the queue or one of the cluster's live rollouts."""
    var s = _services("stages = [100]")
    var def_ = _app(s)
    var w = _want(10, 0)
    var declined = _n(_declining(3, 0), w)
    assert_false(can_order(def_, w, current(def_, w, declined, NOW), declined, NOW))
    var mixed = _n(_declining(2, 1), w)
    assert_true(can_order(def_, w, current(def_, w, mixed, NOW), mixed, NOW))


def test_a_host_with_a_halt_of_its_own_is_not_one_the_plan_can_order() raises:
    """orderable.rs:46-54 `held`: a host that reported a halt of the service of its own is held by a rule before the
    plan's gate for as long as it holds it: a plan whose only host left to order holds one has nothing to order, and one
    with another host has. Catches a plan that takes a place in the queue for a host the decision never orders."""
    var s = _services("stages = [100]")
    var def_ = _app(s)
    var w = _want(10, 0)
    var halted = beat("1.0")
    halted.local_halt = Optional[LocalHalt](LocalHalt(Optional[Token](), UInt64(1), Optional[UInt64]()))
    var alone = Fleet(0, QUIET_START)
    alone.record_in("app", id("h01"), role("farm"), halted.copy(), NOW)
    var held = _n(alone, w)
    var view = current(def_, w, held, NOW)
    assert_equal(len(view.members), 1)
    assert_false(can_order(def_, w, view, held, NOW))
    var beside = Fleet(0, QUIET_START)
    beside.record_in("app", id("h01"), role("farm"), halted^, NOW)
    beside.record_in("app", id("h02"), role("farm"), beat("1.0"), NOW)
    var free = _n(beside, w)
    assert_true(can_order(def_, w, current(def_, w, free, NOW), free, NOW))


def _grp() raises -> ServiceDef:
    """The package `app` of the group `grp`."""
    var def_ = ServiceDef("app", ["grp"])
    def_.scope = Optional[GroupScope](
        GroupScope(GroupName.parse("grp"), Optional[Int](), MAX_COUNT, FailedHosts.CONTINUE, False)
    )
    return def_^


def _grp_fleet(lists_old: Bool) raises -> Fleet:
    """`h` of the group, which runs `app` at 1.0 and `old`, of which it has an intent to uninstall (the host lists `old`
    when `lists_old`)."""
    var f = Fleet(0, QUIET_START)
    f.record_named_in("app", id("h"), "grp", beat("1.0"), NOW)
    f.record_named_in("old", id("h"), "grp", beat("1.0"), NOW)
    var node = Node(String("grp"), Platform.LINUX_X86_64, NOW)
    node.features.append(String(INSTALL_FEATURE))
    node.announced.put("app", Health.HEALTHY)
    if lists_old:
        node.announced.put("old", Health.HEALTHY)
    f.note_node(id("h"), node^)
    var marks = f.marks()
    var entries = ServiceAssignments()
    entries.uninstall.put("h", UInt64(1))
    marks.assignments.put("old", entries^)
    f.set_marks(marks^)
    return f^


def _admit(mut f: Fleet, at: String) raises:
    """`h` moving into the group, admitted to `app` at version `at`."""
    f.moves.begin(id("h"), GroupName.parse("grp"))
    var admitted = SMap[Version]()
    admitted.put("app", version(at))
    f.moves.admit(id("h"), admitted^)


def _can_order_h(f: Fleet) raises -> Bool:
    """Whether the plan of `app` at 2.0 over the fleet `f`, which has one member that has not started, can order it."""
    var def_ = _grp()
    var want = desired("2.0", 0, 0)
    var wants = SMap[Desired]()
    wants.put("app", want.copy())
    var nf = native(f, wants)
    var view = current(def_, want, nf, NOW)
    assert_equal(len(view.members), 1)
    assert_true(view.members[0].state == HostState.WAITING)
    return can_order(def_, want, view, nf, NOW)


def test_a_host_moving_into_the_group_is_not_one_the_plan_can_order() raises:
    """orderable.rs:52-54 `held`: of a package made for a group, a host that is moving into the group and is not
    admitted yet is held, and so is one admitted to another version while an uninstall it lists is not done; a host
    that does not list the uninstall, and a host no move holds, are not. Catches a plan that takes a place in the
    queue for a host the decision holds as `moving`."""
    var waiting = _grp_fleet(True)
    waiting.moves.begin(id("h"), GroupName.parse("grp"))
    assert_false(_can_order_h(waiting), "not admitted yet")
    var admitted = _grp_fleet(True)
    _admit(admitted, "1.5")
    assert_false(_can_order_h(admitted), "admitted, with an uninstall it lists not done")
    var done = _grp_fleet(False)
    _admit(done, "1.5")
    assert_true(_can_order_h(done), "admitted, and it lists no uninstall")
    var settled = _grp_fleet(True)
    assert_true(_can_order_h(settled), "no move holds it")


# ---- the services queued at one place ---------------------------------------------------------------


struct _Rig(Movable):
    """A fleet of one host for each package, and the cluster of the packages, in the order the caller made them."""

    var fleet: Fleet
    var wants: SMap[Desired]
    var entries: List[ClusterEntry]

    def __init__(out self):
        self.fleet = Fleet(0, QUIET_START)
        self.wants = SMap[Desired]()
        self.entries = List[ClusterEntry]()

    def add(mut self, group: String, package: String, seq: Int, running: String, target: String) raises:
        """The package `package` of `group` wanting `target`, set under the number `seq`, on one host that runs
        `running`."""
        self.fleet.record_named_in(package, id(group + "-host"), group, beat(running), NOW)
        var want = Desired(version(target), RoleLimits.max_updating_default(), RoleLimits())
        self.wants.put(package, want.copy())
        var def_ = ServiceDef(package, [group])
        def_.scope = Optional[GroupScope](
            GroupScope(GroupName.parse(group), Optional[Int](), MAX_COUNT, FailedHosts.STOP, False)
        )
        var entry = ClusterEntry(def_^, Optional[Desired](want^))
        entry.set_seq = Optional[Int](seq)
        self.entries.append(entry^)

    def build(mut self) raises -> Fleet:
        """The fleet picked by native releases, with the cluster kept."""
        var out = native(self.fleet, self.wants)
        out.set_cluster(self.entries.copy(), NOW)
        return out^


def _joined(names: List[String]) -> String:
    var out = String()
    for i in range(len(names)):
        if i > 0:
            out += ","
        out += names[i]
    return out^


def test_entries_of_a_package_that_wait_at_one_place_are_one_service_in_the_line() raises:
    """queue.rs:184-196 `ahead_of`: entries of the cluster at one place of the queue (the same number, time, group,
    priority and name) are one place, and a service is named once however many entries it has: the service waiting ahead
    of `p` is `q`, once, though `q` is listed twice. Catches a service named twice in the line or a place that counts an
    entry twice."""
    var rig = _Rig()
    rig.add("alpha", "q", 1, "1.0", "2.0")
    rig.add("alpha", "q", 1, "1.0", "2.0")
    rig.add("bravo", "p", 2, "1.0", "2.0")
    var f = rig.build()
    var cluster = f.cluster()
    assert_equal(_joined(ahead_of(cluster, "p", f, NOW)), "q")
    assert_equal(_joined(ahead_of(cluster, "q", f, NOW)), "")


# ---- the agent that installed its own release -------------------------------------------------------


def _hostkeeper_services() raises -> Services:
    return Services.parse('[[service]]\nname = "hostkeeper"\nroles = ["daemon"]\n')


def _hostkeeper_fleet(var b: Heartbeat, agent_runs: String, is_agent: Bool) raises -> Fleet:
    """`d1`, a daemon that takes orders, whose agent runs `agent_runs` and which lists `hostkeeper`, of which its last
    heartbeat is `b`. The agent names itself `hostkeeper` when `is_agent`, else `web`."""
    var f = Fleet(0, QUIET_START)
    f.record_named_in("hostkeeper", id("d1"), "daemon", b^, NOW)
    var node = Node(String("daemon"), Platform.LINUX_X86_64, NOW)
    node.features.append(String(ORDER_FEATURE))
    node.features.append(String(INSTALL_FEATURE))
    node.announced.put("hostkeeper", Health.HEALTHY)
    var name = String("hostkeeper") if is_agent else String("web")
    var agent_name = AgentName.parse(name)
    node.agent = Optional[Agent](Agent(agent_name.take(), version(agent_runs)))
    f.note_node(id("d1"), node^)
    return f^


def _hostkeeper_asked(f: Fleet, target: String) raises -> Decision:
    var wants = SMap[Desired]()
    wants.put("hostkeeper", desired(target, 0, 0))
    return decide_why(_hostkeeper_services(), wants, "hostkeeper", f, id("d1"), NOW)


def test_an_agent_that_installed_its_release_without_running_it_waits_for_the_next() raises:
    """decide.rs:513-525,555, agent_service_tests.rs
    `an_agent_that_installed_its_release_without_running_it_waits_for_the_next`: a daemon whose agent is
    `hostkeeper` at 0.1.83 and lists `hostkeeper` at 0.1.83 with a succeeded update to 0.2.0 behind it has installed
    the release without switching to it: the host is told `unsupported` for 0.2.0, and the next release, 0.3.0, is
    ordered as an update. Catches an agent ordered again and again the update to the release it has installed but
    cannot switch to."""
    var installed = last(beat("0.1.83"), "0.2.0", Outcome.SUCCEEDED)
    var f = _hostkeeper_fleet(installed.copy(), "0.1.83", True)
    assert_equal(_hostkeeper_asked(f, "0.2.0"), Decision.skip(Skip.UNSUPPORTED))
    assert_equal(_hostkeeper_asked(f, "0.3.0"), Decision.update(version("0.3.0")))


def test_a_verdict_of_another_release_or_no_success_does_not_hold_an_old_daemon() raises:
    """decide.rs:513-525, agent_service_tests.rs
    `a_verdict_of_another_release_or_no_success_does_not_hold_an_old_daemon`: a daemon whose agent runs 0.1.83 and
    lists `hostkeeper` at 0.1.83 after a verdict of 0.1.9, succeeded or failed, is still ordered the update to
    0.2.0; so is one with no verdict, one whose agent is another service, and one whose agent already runs the
    release. Catches an old daemon taken for one that installed its release when its last verdict is of another
    release, or the rule applied to a service that is not the agent."""
    var succeeded = last(beat("0.1.83"), "0.1.9", Outcome.SUCCEEDED)
    assert_equal(
        _hostkeeper_asked(_hostkeeper_fleet(succeeded^, "0.1.83", True), "0.2.0"), Decision.update(version("0.2.0"))
    )
    var failed = last(beat("0.1.83"), "0.1.9", Outcome.FAILED)
    assert_equal(
        _hostkeeper_asked(_hostkeeper_fleet(failed^, "0.1.83", True), "0.2.0"), Decision.update(version("0.2.0"))
    )
    assert_equal(
        _hostkeeper_asked(_hostkeeper_fleet(beat("0.1.83"), "0.1.83", True), "0.2.0"), Decision.update(version("0.2.0"))
    )
    var installed = last(beat("0.1.83"), "0.2.0", Outcome.SUCCEEDED)
    assert_equal(
        _hostkeeper_asked(_hostkeeper_fleet(installed^, "0.1.83", False), "0.2.0"), Decision.update(version("0.2.0"))
    )
    assert_equal(
        _hostkeeper_asked(_hostkeeper_fleet(beat("0.2.0"), "0.2.0", True), "0.2.0"), Decision.skip(Skip.UP_TO_DATE)
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
