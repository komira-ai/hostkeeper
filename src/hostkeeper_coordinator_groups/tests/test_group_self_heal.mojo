# =============================================================================
# test_group_self_heal.mojo -- a group that paused self-healing, and the hosts a halt names or an operator excluded.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/halt_heal_tests.rs::a_group_that_paused_self_healing_is_not_retried_until_it_resumes and
# readiness_restart_tests.rs::a_group_that_paused_self_healing_is_not_restarted and a_host_a_halt_saw_or_an_excluded_host_is_not_restarted,
# which run a coordinator over host groups: the policy of a group that sets `self_heal_paused` stops the retry of its halts and the
# restart of its services until the policy is put again unpaused, and a host a standing halt names only as a later report of its
# own, or an operator excluded, is not restarted. The decision of each rule is the fleet package's (test_halt_heal.mojo,
# test_readiness_restart.mojo).
#
# Not ported: nothing of these tests. Differences from the Rust: a host's heartbeats between two of a test's are sent by the helper
# `_ask` below, every 15 seconds, as the Rust `between` sends them; the retry and the restart are read from the orders, the audit
# and the marks of the group, where the Rust reads them from its farm over files.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.hostgroups import RolloutPolicy
from hostkeeper_proto.release import Manifest, Readiness, Target, TargetList
from hostkeeper_wire import Health, Outcome, Phase, ServiceBeat, Token, UpdateResult

from hostkeeper_coordinator_store.host_groups import GroupName

from hostkeeper_decide.testing import digest, version

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import beat_of, runs
from hostkeeper_coordinator_fleet.testing_calls import PERIOD, Said, installer
from hostkeeper_coordinator_fleet.testing_releases import apt_entry, list_of
from hostkeeper_coordinator_groups.testing_assign import (
    ask_typed,
    exclude_host,
    serviced,
    set_targets,
)
from hostkeeper_coordinator_groups.testing_group_farm import (
    group_with,
    host_in,
    marks_in,
    new_farm,
    one_stage,
    order_on,
    set_in,
)
from hostkeeper_coordinator_groups.testing import entries
from hostkeeper_coordinator_groups.testing_host_groups import SELF, World, packages_of

comptime GROUP: StaticString = "farm-linux"
comptime PACKAGE: StaticString = "tierstore"
comptime AFTER: Int = 300
comptime START: Int = 3000


def _halting(running: String, target: String) raises -> ServiceBeat:
    """`PACKAGE` as a host reports it running `running`, healthy, its update to `target` halted (`not_ready`)."""
    var one = runs(String(PACKAGE), running)
    var last = UpdateResult(version(target), Outcome.FAILED)
    last.phase = Optional[Phase](Phase.HALT)
    last.reason = Token.parse(String("not_ready"))
    one.last_update = Optional[UpdateResult](last^)
    return one^


def _beats(var one: ServiceBeat) raises -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(runs(String(SELF), "1.0"))
    out.append(one^)
    return out^


def _cleared(world: World) raises -> List[String]:
    """The groups of the `clear_halt` entries, with the one that made them."""
    var out = List[String]()
    var all = world.audit()
    for i in range(len(all)):
        if all[i].action == "clear_halt":
            out.append(String(all[i].host_group.or_else(""), "/", all[i].by))
    return out^


def _unpaused(mut world: World) raises:
    """Puts the group again with a policy that names nothing, so that its self-healing is not paused."""
    var generation = world.group(String(GROUP)).generation
    _ = world.put_with(String(GROUP), packages_of(SELF, String(PACKAGE)), Optional[RolloutPolicy](), Optional[UInt64](generation))


# Proves: a group that paused self-healing (`self_heal_paused`) is not retried, and the first heartbeat after the policy is put
# again unpaused retries it: the halt is cleared once, `clear_halt` by the coordinator naming the group, and its generation counts.
# Catches: a pause the policy sets and the decision does not read.
def test_a_group_that_paused_self_healing_is_not_retried_until_it_resumes() raises:
    """A group that paused self-healing is not retried until it resumes."""
    var world = serviced()
    group_with(world, String(GROUP), String(PACKAGE), one_stage(Optional[UInt32](), True))
    host_in(world, "n1", String(GROUP))
    world.deploy(String(GROUP), String(PACKAGE), "0.3.224", 1)
    _ = order_on(world, "n1", beat_of(installer(), _beats(_halting("0.3.223", "0.3.224"))))
    assert_true(Bool(marks_in(world, String(GROUP), String(PACKAGE)).halt))
    world.deploy(String(GROUP), String(PACKAGE), "0.3.225", 2)
    _ = order_on(world, "n1", beat_of(installer(), _beats(_halting("0.3.223", "0.3.224"))))
    assert_true(Bool(marks_in(world, String(GROUP), String(PACKAGE)).halt))
    assert_equal(Int(marks_in(world, String(GROUP), String(PACKAGE)).halt_generation), 0)

    _unpaused(world)
    _ = order_on(world, "n1", beat_of(installer(), _beats(_halting("0.3.223", "0.3.224"))))
    assert_false(Bool(marks_in(world, String(GROUP), String(PACKAGE)).halt))
    assert_equal(Int(marks_in(world, String(GROUP), String(PACKAGE)).halt_generation), 1)
    var cleared = _cleared(world)
    assert_equal(len(cleared), 1)
    assert_equal(cleared[0], String(GROUP, "/coordinator"))


def _readiness_targets(package: String) raises -> Dict[String, TargetList]:
    """The release of `package` whose manifest has a health URL and a readiness window of `AFTER` seconds, for each platform."""
    var out = Dict[String, TargetList]()
    var names = List[String]()
    names.append(String("linux-x86_64"))
    names.append(String("linux-arm64"))
    names.append(String("macos-arm64"))
    for i in range(len(names)):
        var entry = apt_entry(package, digest(7), String("1:7.0-1"))
        var manifest = entry.manifest.value().copy()
        manifest.health_url = Optional[String](String("http://127.0.0.1:9300/readyz"))
        manifest.readiness = Optional[Readiness](Readiness(UInt64(AFTER), Optional[UInt32]()))
        manifest.run = List[String]()
        manifest.run.append(String(package, ".service"))
        entry.manifest = Optional[Manifest](manifest^)
        var entries = List[Target]()
        entries.append(entry^)
        out[names[i]] = list_of(entries^)
    return out^


def _unready(package: String, reason: String) raises -> ServiceBeat:
    """`package` at the desired 2.0, which does not answer: unhealthy for `reason`."""
    var one = runs(package, "2.0")
    one.health = Health.UNHEALTHY
    one.health_reason = Optional[String](reason.copy())
    return one^


def _halting_unready(package: String) raises -> ServiceBeat:
    """`package` at 2.0, unhealthy, with a last update to 2.1 that halted (`not_ready`)."""
    var one = _unready(package, "status_non_2xx")
    var last = UpdateResult(version("2.1"), Outcome.FAILED)
    last.phase = Optional[Phase](Phase.HALT)
    last.reason = Token.parse(String("not_ready"))
    one.last_update = Optional[UpdateResult](last^)
    return one^


def _order(mut world: World, grouped: Bool, host: String, var services: List[ServiceBeat]) raises -> Optional[Order]:
    """The typed order for a heartbeat of `host`, a daemon that takes installs, that lists `services`."""
    if grouped:
        return order_on(world, host, beat_of(installer(), services^))
    return ask_typed(world, host, String("daemon"), beat_of(installer(), services^)).order.copy()


def _ask(
    mut world: World, grouped: Bool, mut said: Said, at: Int, host: String, var services: List[ServiceBeat]
) raises -> Optional[Order]:
    """The order for a heartbeat of `host` at `at`, the host having repeated its last heartbeat every `PERIOD` seconds since it
    said it, so that no silence of the host ends a window the test means to keep open."""
    if said.heard:
        var next = said.at + PERIOD
        while next < at:
            world.rig.at(next)
            _ = _order(world, grouped, host, said.services.copy())
            next += PERIOD
    world.rig.at(at)
    said.services = services.copy()
    said.at = at
    said.heard = True
    return _order(world, grouped, host, services^)


def _restarts(order: Optional[Order], package: String) -> Bool:
    """Whether `order` is the restart of `package`: a force of it under a restart's order id."""
    return (
        Bool(order)
        and order.value().kind == Order.FORCE
        and order.value().service == package
        and order.value().order_id.startswith("readiness-restart-")
    )


def _restarted(world: World, group: String) raises -> Int:
    """How many `readiness_restart` entries name the group `group` (empty: none)."""
    var count = 0
    var all = entries(world.rig, String("readiness_restart"))
    for i in range(len(all)):
        if all[i].host_group.or_else("") == group:
            count += 1
    return count


# Proves: a group that paused self-healing (`self_heal_paused`) is not restarted, and the host is restarted once the policy is put
# again unpaused, a window after: the force of the running version is ordered, audited once `readiness_restart` naming the group.
# Catches: a pause the policy sets that the restart does not read.
def test_a_group_that_paused_self_healing_is_not_restarted() raises:
    """A group that paused self-healing is not restarted."""
    var world = new_farm()
    group_with(world, String(GROUP), String(PACKAGE), one_stage(Optional[UInt32](), True))
    host_in(world, "n1", String(GROUP))
    _ = set_in(
        world,
        String(GROUP),
        String('{"service":"', PACKAGE, '","version":"2.0"}'),
        Optional[Dict[String, TargetList]](_readiness_targets(String(PACKAGE))),
    )
    world.rig.at(START - 1)
    var said = Said()
    var primed = _ask(world, True, said, START - 1, "n1", _beats(runs(String(PACKAGE), "2.0")))
    assert_false(Bool(primed))
    for at in [START, START + AFTER, START + 2 * AFTER]:
        assert_false(Bool(_ask(world, True, said, at, "n1", _beats(_unready(String(PACKAGE), "status_non_2xx")))))

    _unpaused(world)
    # The window starts at the first heartbeat after the pause is lifted.
    var resumed = START + 2 * AFTER + PERIOD
    assert_false(Bool(_ask(world, True, said, resumed, "n1", _beats(_unready(String(PACKAGE), "status_non_2xx")))))
    var early = START + 3 * AFTER + PERIOD - 1
    assert_false(Bool(_ask(world, True, said, early, "n1", _beats(_unready(String(PACKAGE), "status_non_2xx")))))
    var order = _ask(world, True, said, early + 1, "n1", _beats(_unready(String(PACKAGE), "status_non_2xx")))
    assert_true(Bool(order))
    assert_equal(order.value().kind, Order.FORCE)
    assert_equal(order.value().service, String(PACKAGE))
    assert_equal(_restarted(world, String(GROUP)), 1)


# Proves: a host a standing halt names only as a later report of its own (`halt_seen`, the halt raised by another host) is not
# restarted, and nor is a host an operator excluded from the service, though each stays unready over three windows.
# Catches: a restart of a host whose halt an operator is to look at because another host raised the halt first, or of a host the
# coordinator does not count for the service.
def test_a_host_a_halt_saw_or_an_excluded_host_is_not_restarted() raises:
    """A host a halt saw, or an excluded host, is not restarted."""
    var world = serviced()
    set_targets(
        world,
        "web",
        "2.0",
        String(
            '{"linux-x86_64":{"entries":[{"installer":"apt","digest":"',
            digest(7),
            '","manifest":{"health_url":"http://127.0.0.1:9300/readyz","readiness":{"restart_after_secs":',
            AFTER,
            '}}}]}}',
        ),
    )
    world.rig.at(START - 1)
    var d1 = Said()
    var d3 = Said()
    assert_false(Bool(_ask(world, False, d1, START - 1, "d1", _one(runs(String("web"), "2.0")))))
    assert_false(Bool(_ask(world, False, d1, START, "d1", _one(_halting_unready(String("web"))))))
    assert_false(Bool(_ask(world, False, d3, START + 1, "d3", _one(runs(String("web"), "2.0")))))
    for at in [START + 2, START + 2 + AFTER, START + 2 + 2 * AFTER]:
        assert_false(Bool(_ask(world, False, d3, at, "d3", _one(_halting_unready(String("web"))))))
    var halt = world.ops().halt_in(Optional[GroupName](), String("web"))
    assert_equal(halt.value().node_id, "d1")
    var seen = world.ops().halt_seen_in(Optional[GroupName](), String("web"))
    var saw = False
    for i in range(len(seen)):
        if seen[i].node_id == "d3":
            saw = True
    assert_true(saw)
    assert_equal(_restarted(world, ""), 0)

    var other = serviced()
    set_targets(
        other,
        "web",
        "2.0",
        String(
            '{"linux-x86_64":{"entries":[{"installer":"apt","digest":"',
            digest(7),
            '","manifest":{"health_url":"http://127.0.0.1:9300/readyz","readiness":{"restart_after_secs":',
            AFTER,
            '}}}]}}',
        ),
    )
    other.rig.at(START - 1)
    var host = Said()
    assert_false(Bool(_ask(other, False, host, START - 1, "d1", _one(runs(String("web"), "2.0")))))
    other.enroll("d1")
    exclude_host(other, "web", "d1", "a disk swap")
    for at in [START, START + AFTER, START + 2 * AFTER]:
        assert_false(Bool(_ask(other, False, host, at, "d1", _one(_unready(String("web"), "status_non_2xx")))))
    assert_equal(len(entries(other.rig, String("readiness_restart"))), 0)


def _one(var beat: ServiceBeat) -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(beat^)
    return out^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
