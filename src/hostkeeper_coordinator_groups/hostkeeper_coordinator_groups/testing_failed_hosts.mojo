# =============================================================================
# testing_failed_hosts.mojo -- what the tests of a group's `failed_hosts` share: groups of hosts that fail an update.
# =============================================================================
#
# The helpers of crates/hostkeeper-coordinator/src/failed_hosts_tests.rs and stuck_rollouts_tests.rs (`two_groups`, `rolls`,
# `failure`, `update_failed`, `web_failed`, `plan_of`, `stamp`): a group `build` of hosts that lists `web` under a policy, a
# group `two` with `db` on one host `t1`, `web` then `db` set to 2.0, and the heartbeats of hosts that failed an update. A public
# module, since a test file cannot import a sibling test file.
# =============================================================================

from std.testing import assert_equal, assert_false

from hostkeeper_proto.hostgroups import FailedHosts, RolloutPolicy
from hostkeeper_proto.rollouts import RolloutPlan
from hostkeeper_wire import Class, Health, LocalHalt, Outcome, Phase, ServiceBeat, Token, UpdateResult

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import beat_of, runs
from hostkeeper_coordinator_fleet.testing_calls import installer

from hostkeeper_coordinator_groups.group_reach import Reached, reach_one
from hostkeeper_coordinator_groups.group_rollouts import group_plan
from hostkeeper_coordinator_groups.testing_group_farm import (
    group_of,
    group_with,
    host_in,
    new_farm,
    order_on,
    pairs,
    reply_text,
    stages_of,
    tell,
    tell_with,
    want,
)
from hostkeeper_coordinator_groups.testing_host_groups import SELF, World, empty_policy


def six() -> List[String]:
    """The hosts `b1` to `b6`."""
    return hosts_of("b1", "b2", "b3", "b4", "b5", "b6")


def hosts_of(*names: String) -> List[String]:
    """`names`, as a list."""
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def at(world: World, secs: Int):
    """Moves the coordinator's clock to `secs`."""
    world.rig.at(secs)


def stamp(mut world: World) raises:
    """Takes the fleet's lock once, so the cluster stamps the desired versions set so far."""
    var seams = world.group_seams()
    world.rig.c.core.lock_fleet(seams)
    world.rig.c.core.unlock_fleet()


def failure(target: String, phase: Optional[Phase], class_: Optional[Class], reason: String, detail: String) raises -> UpdateResult:
    """A failed report of `target`: `phase` and `class_` as given, with `reason` and `detail`, the first try of its order."""
    var report = UpdateResult(version(target), Outcome.FAILED)
    report.phase = phase
    report.class_ = class_
    report.reason = Token.parse(reason)
    report.order_try = Optional[UInt64](UInt64(1))
    report.detail = Optional[String](detail.copy())
    return report^


def invalid() raises -> UpdateResult:
    """A failure the host cannot clear by itself: the manifest of the release does not parse."""
    return failure(
        "2.0", Optional[Phase](Phase.BEFORE_COMMIT), Optional[Class](Class.RELEASE), "manifest_invalid", "the manifest does not parse"
    )


def busy() raises -> UpdateResult:
    """A failure the host can clear by itself."""
    return failure("2.0", Optional[Phase](), Optional[Class](), "busy", "another update runs")


def update_failed(service: String, running: String, report: UpdateResult) raises -> ServiceBeat:
    """What a host that runs `running` of `service` and failed its update to the report's target reports."""
    var beat = runs(service, running)
    beat.last_update = Optional[UpdateResult](report.copy())
    return beat^


def web_failed(report: UpdateResult) raises -> List[ServiceBeat]:
    """The beat of a host that runs `hostkeeper` 1.0 and `web` 1.0, and failed `web` 2.0 by `report`."""
    var out = List[ServiceBeat]()
    out.append(runs(String(SELF), "1.0"))
    out.append(update_failed(String("web"), "1.0", report))
    return out^


def failed_in_place() raises -> List[ServiceBeat]:
    """What a host reports that switched `web` to 2.0, failed after the switch and was left there, not healthy."""
    var beat = runs(String("web"), "2.0")
    beat.health = Health.UNHEALTHY
    beat.last_update = Optional[UpdateResult](
        failure(
            "2.0",
            Optional[Phase](Phase.AFTER_COMMIT),
            Optional[Class](Class.RELEASE),
            "not_serving",
            "the service did not come up",
        )
    )
    var out = List[ServiceBeat]()
    out.append(runs(String(SELF), "1.0"))
    out.append(beat^)
    return out^


def slot_continue() -> RolloutPolicy:
    """One stage of every host, one host updating at a time."""
    var policy = empty_policy()
    policy.stages = stages_of(100)
    policy.max_updating = Optional[UInt32](UInt32(1))
    return policy^


def two_groups(hosts: List[String], var policy: RolloutPolicy) raises -> World:
    """A group `build` of `hosts` listing `web` under `policy`, and a group `two` with `db` on `t1`; `web` set to 2.0, then `db`,
    each host heard at 1.0 first, with one live rollout at a time."""
    var world = new_farm()
    world.rig.c.core.set_live_rollouts(1)
    group_with(world, String("build"), String("web"), policy^)
    group_of(world, String("two"), String("db"))
    for i in range(len(hosts)):
        host_in(world, hosts[i], String("build"))
        assert_equal(reply_text(tell(world, hosts[i], pairs((String("web"), "1.0")))), "nothing", hosts[i])
    host_in(world, String("t1"), String("two"))
    assert_equal(reply_text(tell(world, String("t1"), pairs((String("db"), "1.0")))), "nothing")
    at(world, 2005)
    want(world, String("build"), String("web"), "2.0")
    stamp(world)
    at(world, 2006)
    want(world, String("two"), String("db"), "2.0")
    stamp(world)
    return world^


def told(mut world: World, host: String, running: String) raises -> String:
    """The reply to a heartbeat of `host` that runs `web` `running`, as a test reads it."""
    return reply_text(tell(world, host, pairs((String("web"), running))))


def told_failed(mut world: World, host: String, var beats: List[ServiceBeat]) raises -> String:
    """The reply to a heartbeat of `host` that lists `beats`, as a test reads it."""
    return reply_text(tell_with(world, host, beats^))


def order_with(mut world: World, host: String, var services: List[ServiceBeat]) raises -> Optional[Order]:
    """The typed order a daemon that takes installs is given for a heartbeat that lists hostkeeper and `services`, each as
    given."""
    var listed = List[ServiceBeat]()
    listed.append(runs(String(SELF), "1.0"))
    for i in range(len(services)):
        listed.append(services[i].copy())
    return order_on(world, host, beat_of(installer(), listed^))


def try_of(order: Optional[Order]) -> Optional[UInt64]:
    """The try of the update `order` is, if it is one of `web`."""
    if order and order.value().kind == Order.UPDATE and order.value().service == "web":
        return Optional[UInt64](order.value().order_try)
    return Optional[UInt64]()


def one_web(version_text: String) raises -> List[ServiceBeat]:
    """The beats of a host that runs `web` at `version_text`."""
    var out = List[ServiceBeat]()
    out.append(runs(String("web"), version_text))
    return out^


def retried(hosts: List[String], var policy: RolloutPolicy) raises -> World:
    """A group `r` of `hosts` listing `web` under `policy`, `web` set to 2.0 with a release whose entries a daemon that takes
    installs is ordered, each host heard at 1.0 first."""
    var world = new_farm()
    group_with(world, String("r"), String("web"), policy^)
    for i in range(len(hosts)):
        host_in(world, hosts[i], String("r"))
        assert_false(Bool(order_with(world, hosts[i], one_web("1.0"))), hosts[i])
    at(world, 2005)
    world.deploy(String("r"), String("web"), "2.0", 1)
    return world^


def halted_here(service: String, running: String, reason: String, generation: UInt64, age_secs: UInt64) raises -> ServiceBeat:
    """What a host that holds a halt of its own of `service` reports: it runs `running`, and holds the generation `generation` of
    a halt for `reason`, written `age_secs` ago."""
    var beat = runs(service, running)
    beat.local_halt = Optional[LocalHalt](LocalHalt(Token.parse(reason), generation, Optional[UInt64](age_secs)))
    return beat^


def install_failed(service: String, report: UpdateResult) raises -> ServiceBeat:
    """What a host whose first install of `service` failed reports: the package is staged, never run (`absent`), and its last
    update is `report`."""
    var beat = ServiceBeat(service.copy(), report.target.copy(), Health.ABSENT)
    beat.last_update = Optional[UpdateResult](report.copy())
    return beat^


def stops() -> RolloutPolicy:
    """A policy whose failed hosts hold their stage (`failed_hosts = stop`)."""
    var policy = empty_policy()
    policy.failed_hosts = FailedHosts(FailedHosts.FAILED_HOSTS_STOP)
    return policy^


def db_set_last(mut world: World, secs: Int) raises:
    """The group `two` with `db` on one host `t1` that runs `1.0`, and `db` set to `2.0` after every version set before: the
    service of another group that must not wait."""
    assert_equal(reply_text(tell(world, String("t1"), pairs((String("db"), "1.0")))), "nothing")
    at(world, secs)
    want(world, String("two"), String("db"), "2.0")
    stamp(world)


def db_told(mut world: World) raises -> String:
    """The reply to a heartbeat of `t1`, the host of `db`, which runs 1.0, as a test reads it."""
    return reply_text(tell(world, String("t1"), pairs((String("db"), "1.0"))))


def rolls(mut world: World, host: String) raises:
    """Orders `host` `web` 2.0 and has it report it runs it."""
    assert_equal(told(world, host, "1.0"), "update web 2.0", host)
    assert_equal(told(world, host, "2.0"), "nothing", host)


def _plan_of(mut world: World, group: String, package: String) raises -> RolloutPlan:
    var groups = world.rig.c.core.desired.held_copy().host_groups.groups.copy()
    var one: Reached
    try:
        one = reach_one(groups, world.rig.c.core.ops.state(), world.rig.c.core.services, package, group)
    except _:
        raise Error("no group ", group, " lists ", package)
    var plan = group_plan(world.rig.c, one, world.rig.c.core.fleet_state().fleet)
    return plan.take()


def plan_waiting(mut world: World, group: String, package: String) raises -> Int:
    """The wait of the plan of `package` in the group `group` as the status says it (a `PlanWait`)."""
    return _plan_of(world, group, package).waiting.value


def plan_holds(mut world: World, group: String, package: String) raises -> String:
    """What the plan of `package` in the group `group` waits on and the place it takes in the queue: the services it waits on
    joined by commas, then `@` and its position (`0` for none), as `js@0`."""
    var plan = _plan_of(world, group, package)
    var out = String()
    for i in range(len(plan.waiting_on)):
        if i > 0:
            out += ","
        out += plan.waiting_on[i]
    var place = 0
    if plan.queue_position:
        place = Int(plan.queue_position.value())
    return String(out, "@", place)
