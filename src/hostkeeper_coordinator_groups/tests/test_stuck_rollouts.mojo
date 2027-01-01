# =============================================================================
# test_stuck_rollouts.mojo -- a plan with nothing to order holds no other group's service.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/stuck_rollouts_tests.rs that drive a coordinator holding groups through the heartbeats
# of enrolled hosts: a_host_that_holds_its_own_halt_holds_no_other_service,
# a_service_whose_hosts_all_wait_for_an_earlier_package_does_not_hold_the_queue,
# a_package_that_failed_on_its_first_host_holds_nobody_else and hosts_that_refused_for_a_moment_hold_nobody_else: a service whose
# every host left is one the decision never orders is not live, so `db` of another group, set after it, is ordered, and the plan of
# the service says `nothing_to_order` (read through `group_plan`); and the two tests of a host that is moving,
# a_host_that_is_moving_into_its_group_holds_no_other_service and an_admitted_host_whose_uninstall_waits_holds_no_other_service.
# Every test of the Rust file is ported.
#
# Differences from the Rust: the plan's wait and its queue place are read through `group_plan` and not through `Releases.Status`
# (H11), and a host's halt is the one the host reports.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import RolloutPolicy, RollbackMode
from hostkeeper_proto.rollouts import PlanWait
from hostkeeper_proto.operator import HoldRequest, HoldScope as ProtoScope, WholeFleet
from hostkeeper_wire import Class, DeferredReport, Phase, ServiceBeat, Token

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_groups.operator_holds import hold
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_fleet.testing import runs
from hostkeeper_coordinator_groups.testing_failed_hosts import (
    at,
    db_set_last,
    db_told,
    failure,
    halted_here,
    install_failed,
    order_with,
    plan_holds,
    plan_waiting,
    stamp,
    stops,
    told,
    told_failed,
    update_failed,
)
from hostkeeper_coordinator_groups.testing_group_farm import (
    group_of,
    group_with,
    host_in,
    new_farm,
    pairs,
    reply_text,
    stages_of,
    tell,
    want,
    why_in_groups,
)
from hostkeeper_coordinator_groups.testing_host_groups import SELF, World, empty_policy


def _two_halves() -> List[String]:
    var out = List[String]()
    out.append(String("s1"))
    out.append(String("s2"))
    out.append(String("s3"))
    out.append(String("s4"))
    out.append(String("s5"))
    out.append(String("s6"))
    return out^


# Proves: a service whose stage-1 host is done and whose one host left to order holds a halt of its own (`halted_here`) does not
# hold another group's service: `db`, set after it, is ordered, and `web`'s plan says it has nothing to order (`nothing_to_order`)
# and waits on no service. Once the host's halt is lifted, `web` may order it again: the host is ordered `web` once `db` is no longer
# live.
# Catches: a plan "under way" whose only host left is one the decision never orders (it is held `halted_here` before the plan's
# gate), which stays live and keeps every other service of every group at `rollout_elsewhere` for as long as the host keeps its halt.
def test_a_host_that_holds_its_own_halt_holds_no_other_service() raises:
    """A host that holds its own halt holds no other service."""
    var world = new_farm()
    var policy = empty_policy()
    policy.stages = stages_of(50, 100)
    group_with(world, String("one"), String("web"), policy^)
    group_of(world, String("two"), String("db"))
    host_in(world, String("o1"), String("one"))
    host_in(world, String("o2"), String("one"))
    host_in(world, String("t1"), String("two"))
    assert_equal(told(world, "o1", "1.0"), "nothing")
    var beats = List[ServiceBeat]()
    beats.append(runs(String(SELF), "1.0"))
    beats.append(halted_here(String("web"), "1.0", "tainted", 0, 60))
    assert_equal(told_failed(world, "o2", beats^), "nothing")
    at(world, 2005)
    want(world, String("one"), String("web"), "2.0")
    stamp(world)
    assert_equal(told(world, "o1", "1.0"), "update web 2.0")
    assert_equal(told(world, "o1", "2.0"), "nothing")
    db_set_last(world, 2010)
    var again = List[ServiceBeat]()
    again.append(runs(String(SELF), "1.0"))
    again.append(halted_here(String("web"), "1.0", "tainted", 0, 120))
    assert_equal(told_failed(world, "o2", again^), "nothing")
    assert_equal(why_in_groups(world, "web", "o2"), "halted_here")

    assert_equal(db_told(world), "update db 2.0")
    assert_equal(plan_waiting(world, "one", "web"), PlanWait.PLAN_WAIT_NOTHING_TO_ORDER)
    assert_equal(plan_holds(world, "one", "web"), "@0")

    assert_equal(reply_text(tell(world, String("t1"), pairs((String("db"), "2.0")))), "nothing")
    assert_equal(told(world, "o2", "1.0"), "update web 2.0")


# Proves: in a group listing `tierstore` before `js`, whose failed hosts hold their stage (`failed_hosts = stop`), a host whose install
# of `tierstore` failed (`failed_here`) and a host that waits behind it (`stage_failed`) leave `js` with no host it can order: both
# are `install_order`. `js` takes no place in the queue (`db` of another group, set after `js`, is ordered, and waits on no service),
# and its plan says `nothing_to_order`.
# Catches: a queued service whose every host waits `install_order` behind a package that does not install, held at position 1 of the
# queue, and every service of every group set after it waiting on it for as long as the earlier package fails.
def test_a_service_whose_hosts_all_wait_for_an_earlier_package_does_not_hold_the_queue() raises:
    """A service whose hosts all wait for an earlier package does not hold the queue."""
    var world = new_farm()
    world.rig.c.core.set_live_rollouts(1)
    _ = world.put_with("mac", _packages("tierstore", "js"), Optional[RolloutPolicy](stops()))
    group_of(world, String("two"), String("db"))
    host_in(world, String("m1"), String("mac"))
    host_in(world, String("m2"), String("mac"))
    host_in(world, String("t1"), String("two"))
    assert_false(Bool(order_with(world, "m1", List[ServiceBeat]())))
    assert_false(Bool(order_with(world, "m2", List[ServiceBeat]())))
    at(world, 2005)
    world.deploy(String("mac"), String("tierstore"), "2.0", 1)
    stamp(world)
    at(world, 2006)
    world.deploy(String("mac"), String("js"), "2.0", 2)
    stamp(world)
    var missing = failure(
        "2.0",
        Optional[Phase](Phase.BEFORE_COMMIT),
        Optional[Class](Class.ENVIRONMENT),
        "config_missing",
        "there is no configuration file",
    )
    var first = order_with(world, "m1", List[ServiceBeat]())
    assert_true(Bool(first) and first.value().kind == Order.INSTALL)
    var failed = List[ServiceBeat]()
    failed.append(install_failed(String("tierstore"), missing))
    assert_false(Bool(order_with(world, "m1", failed^)))
    assert_false(Bool(order_with(world, "m2", List[ServiceBeat]())))
    assert_equal(why_in_groups(world, "tierstore", "m1"), "failed_here")
    assert_equal(why_in_groups(world, "tierstore", "m2"), "stage_failed")
    assert_equal(why_in_groups(world, "js", "m1"), "install_order")
    assert_equal(why_in_groups(world, "js", "m2"), "install_order")
    db_set_last(world, 2010)

    assert_equal(db_told(world), "update db 2.0")
    assert_equal(plan_waiting(world, "mac", "js"), PlanWait.PLAN_WAIT_NOTHING_TO_ORDER)
    assert_equal(plan_holds(world, "mac", "js"), "@0")


# Proves: a new package whose first install failed on the first host of its group, whose failed hosts hold their stage
# (`failed_hosts = stop`; `manifest_invalid`: the host `failed_here`, the other `stage_failed`) holds no service of another group,
# though the package listed after it in its group has no host it can order (each waits `install_order`): `db` in group `two`, set
# after both, is ordered, and the later package's plan says `nothing_to_order`.
# Catches: a failed first install that keeps the rest of the fleet waiting behind the package listed after it, until an operator
# holds something by hand.
def test_a_package_that_failed_on_its_first_host_holds_nobody_else() raises:
    """A package that failed on its first host holds nobody else."""
    var world = new_farm()
    world.rig.c.core.set_live_rollouts(1)
    _ = world.put_with("one", _packages("cfg", "svc"), Optional[RolloutPolicy](stops()))
    group_of(world, String("two"), String("db"))
    host_in(world, String("o1"), String("one"))
    host_in(world, String("o2"), String("one"))
    host_in(world, String("t1"), String("two"))
    assert_false(Bool(order_with(world, "o1", List[ServiceBeat]())))
    assert_false(Bool(order_with(world, "o2", List[ServiceBeat]())))
    at(world, 2005)
    world.deploy(String("one"), String("cfg"), "2.0", 1)
    stamp(world)
    at(world, 2006)
    world.deploy(String("one"), String("svc"), "2.0", 2)
    stamp(world)
    var first = order_with(world, "o1", List[ServiceBeat]())
    assert_true(Bool(first) and first.value().kind == Order.INSTALL)
    var invalid = failure(
        "2.0",
        Optional[Phase](Phase.BEFORE_COMMIT),
        Optional[Class](Class.RELEASE),
        "manifest_invalid",
        "the manifest does not parse",
    )
    var failed = List[ServiceBeat]()
    failed.append(install_failed(String("cfg"), invalid))
    assert_false(Bool(order_with(world, "o1", failed^)))
    assert_false(Bool(order_with(world, "o2", List[ServiceBeat]())))
    assert_equal(why_in_groups(world, "cfg", "o1"), "failed_here")
    assert_equal(why_in_groups(world, "cfg", "o2"), "stage_failed")
    assert_equal(why_in_groups(world, "svc", "o2"), "install_order")
    db_set_last(world, 2010)

    assert_equal(db_told(world), "update db 2.0")
    assert_equal(plan_waiting(world, "one", "svc"), PlanWait.PLAN_WAIT_NOTHING_TO_ORDER)
    assert_equal(plan_holds(world, "one", "svc"), "@0")


# Proves: two hosts of six, in a group whose failed hosts hold their stage (`failed_hosts = stop`), that refused an update of `web`
# for a moment (`busy`, a refusal with no phase and no class) leave its plan held by its failed hosts (`failed_host`), a rule of the
# plan that is no halt: the version is not marked bad, a service of another group set after it is ordered, and the plan waits on no
# service.
# Catches: a refusal for a moment read as a release failure that marks the version bad, or a plan held by its failed hosts that holds
# every other service of the cluster.
def test_hosts_that_refused_for_a_moment_hold_nobody_else() raises:
    """Hosts that refused for a moment hold nobody else."""
    var world = new_farm()
    world.rig.c.core.set_live_rollouts(1)
    var policy = stops()
    policy.stages = stages_of(100)
    policy.rollback = RollbackMode(RollbackMode.ROLLBACK_MODE_AUTOMATIC)
    group_with(world, String("six"), String("web"), policy^)
    group_of(world, String("two"), String("db"))
    var hosts = _two_halves()
    for i in range(len(hosts)):
        host_in(world, hosts[i], String("six"))
        assert_equal(told(world, hosts[i], "1.0"), "nothing")
    host_in(world, String("t1"), String("two"))
    at(world, 2005)
    want(world, String("six"), String("web"), "2.0")
    stamp(world)
    for i in range(len(hosts)):
        assert_equal(told(world, hosts[i], "1.0"), "update web 2.0")
    var refused = failure("2.0", Optional[Phase](), Optional[Class](), "busy", "another order of the service holds it")
    for i in range(2):
        var beats = List[ServiceBeat]()
        beats.append(runs(String(SELF), "1.0"))
        beats.append(update_failed(String("web"), "1.0", refused))
        assert_equal(told_failed(world, hosts[i], beats^), "nothing")
    for i in range(2, 6):
        assert_equal(told(world, hosts[i], "2.0"), "nothing")
    db_set_last(world, 2010)

    assert_equal(why_in_groups(world, "web", "s1"), "failed_here")
    assert_equal(db_told(world), "update db 2.0")
    assert_equal(plan_waiting(world, "six", "web"), PlanWait.PLAN_WAIT_FAILED_HOST)
    assert_equal(plan_holds(world, "six", "web"), "@0")
    var held = world.rig.c.core.desired.held_copy().host_groups.groups.get("six").value().desired.get("web").value().version.copy()
    assert_true(held == version("2.0"))


def _on(*specs: String) -> List[Tuple[String, String]]:
    """The packages a host runs, each as `name@version`."""
    var out = List[Tuple[String, String]]()
    for spec in specs:
        var at = String(spec).find("@").or_else(-1)
        out.append((String(String(spec)[byte = 0:at]), String(String(spec)[byte = at + 1 :])))
    return out^


def _wide() -> RolloutPolicy:
    """The wide policy: everything may go at once, in one stage."""
    var policy = empty_policy()
    policy.max_updating = Optional[UInt32](5)
    policy.live_rollouts = Optional[UInt32](4)
    policy.stages = stages_of(100)
    return policy^


def _on_old(declined: Bool) raises -> List[ServiceBeat]:
    """What `m1` lists while it uninstalls the packages of `old`: `oldsvc`, and `oldcfg` unless `declined`, in which case `oldcfg`
    has deferred its uninstall."""
    var out = List[ServiceBeat]()
    out.append(runs(String(SELF), "1.0"))
    out.append(runs(String("oldsvc"), "1.0"))
    var cfg = runs(String("oldcfg"), "1.0")
    if declined:
        cfg.deferred = Optional[DeferredReport](DeferredReport(version("1.0"), Token.parse("busy_host").value().copy(), UInt64(3600)))
    out.append(cfg^)
    return out^


def _hold_on(mut world: World, service: String, host: String) raises:
    var scope = Optional[ProtoScope](ProtoScope(1, Optional[String](host.copy()), Optional[String](), Optional[WholeFleet]()))
    _ = hold(world.rig.c, world.seams, caller(), HoldRequest(scope^, service.copy(), String("looking")))


# Proves: a service whose one host left to order is moving into its group and not admitted yet (`moving`: another package it must
# change, `cfg`, has a paused plan) holds no other group's service: `db`, set after it, is ordered, and its plan says
# `nothing_to_order`.
# Catches: a plan under way that waits on a host's move, which lasts as long as any plan the host joins cannot take it, and holds
# every other service meanwhile.
def test_a_host_that_is_moving_into_its_group_holds_no_other_service() raises:
    """A host that is moving into its group holds no other service."""
    var world = new_farm()
    var policy = empty_policy()
    policy.stages = stages_of(50, 100)
    _ = world.put_with("one", _packages("web", "cfg"), Optional[RolloutPolicy](policy^))
    group_of(world, String("two"), String("db"))
    host_in(world, String("o1"), String("one"))
    world.enroll(String("o2"))
    _ = world.move_to(String("o2"), String("one"))
    host_in(world, String("t1"), String("two"))
    var both = pairs((String("web"), "1.0"), (String("cfg"), "1.0"))
    assert_equal(reply_text(tell(world, String("o1"), both.copy())), "nothing")
    want(world, String("one"), String("cfg"), "2.0")
    world.seed_pause("one", "cfg", True)
    at(world, 2005)
    want(world, String("one"), String("web"), "2.0")
    stamp(world)
    assert_equal(reply_text(tell(world, String("o1"), both.copy())), "update web 2.0")
    assert_equal(reply_text(tell(world, String("o1"), pairs((String("web"), "2.0"), (String("cfg"), "1.0")))), "nothing")
    db_set_last(world, 2010)
    assert_equal(reply_text(tell(world, String("o2"), both.copy())), "nothing")
    assert_equal(why_in_groups(world, "web", "o2"), "moving")

    assert_equal(db_told(world), "update db 2.0")
    assert_equal(plan_waiting(world, "one", "web"), PlanWait.PLAN_WAIT_NOTHING_TO_ORDER)
    assert_equal(plan_holds(world, "one", "web"), "@0")


# Proves: a host admitted to its move whose uninstall is not done (it deferred it) is held `moving`, and a service whose only host
# left is that host, at a version set after the host's admission, takes no place: `db` in another group, set after it, is ordered,
# and its plan says `nothing_to_order`. Once an operator holds both packages the host is to lose, the move goes on around them: the
# host is ordered the install of `svc`.
# Catches: a plan counted as orderable for a host the decision holds `moving` while its uninstalls wait, which kept every later
# service queued behind it; or one that stays held after the uninstalls it waited for are left aside.
def test_an_admitted_host_whose_uninstall_waits_holds_no_other_service() raises:
    """An admitted host whose uninstall waits holds no other service."""
    var world = new_farm()
    world.flag(1)
    _ = world.put_with("old", _packages("oldsvc", "oldcfg"), Optional[RolloutPolicy](_wide()))
    _ = world.put_with("new", _packages("svc", "cfg"), Optional[RolloutPolicy](_wide()))
    group_of(world, String("two"), String("db"))
    host_in(world, String("m1"), String("old"))
    host_in(world, String("t1"), String("two"))
    assert_equal(reply_text(tell(world, String("t1"), pairs((String("db"), "1.0")))), "nothing")
    world.deploy("new", "svc", "2.0", 1)
    world.deploy("new", "cfg", "2.0", 2)
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "")
    _ = world.move_to("m1", "new")
    assert_equal(world.told("m1", _on("oldsvc@1.0", "oldcfg@1.0")), "uninstall oldcfg")
    assert_equal(world.told_beats("m1", _on_old(True)), "")
    at(world, 2005)
    world.deploy("new", "svc", "3.0", 3)
    stamp(world)
    db_set_last(world, 2010)
    assert_equal(world.told_beats("m1", _on_old(True)), "")
    assert_equal(why_in_groups(world, "svc", "m1"), "moving")

    assert_equal(db_told(world), "update db 2.0")
    assert_equal(plan_waiting(world, "new", "svc"), PlanWait.PLAN_WAIT_NOTHING_TO_ORDER)
    assert_equal(plan_holds(world, "new", "svc"), "@0")

    assert_equal(reply_text(tell(world, String("t1"), pairs((String("db"), "2.0")))), "nothing")
    _hold_on(world, "oldsvc", "m1")
    _hold_on(world, "oldcfg", "m1")
    assert_equal(plan_waiting(world, "new", "svc"), PlanWait.PLAN_WAIT_NONE)
    assert_equal(world.told_beats("m1", _on_old(True)), "install svc")


def _packages(*names: String) -> List[String]:
    var out = List[String]()
    out.append(String(SELF))
    for name in names:
        out.append(String(name))
    return out^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
