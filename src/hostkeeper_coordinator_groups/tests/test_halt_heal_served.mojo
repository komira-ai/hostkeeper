# =============================================================================
# test_halt_heal_served.mojo -- a halt clears itself when its host serves the desired version.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/halt_heal_served_tests.rs, which set the desired version as CI does (the groups
# package's `set_service`) and answer heartbeats over a transport that carries typed orders: a_halt_clears_when_its_host_serves_the_desired_version,
# a_halt_with_reports_of_two_hosts_is_not_cleared_by_one, a_host_that_serves_the_desired_version_lifts_its_own_halt and
# a_halt_raised_at_the_desired_version_after_its_cutover_stands. Every time is the rig's clock.
#
# Not ported: nothing of the file.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, LocalHalt, Outcome, Phase, ServiceBeat, Token, UpdateResult

from hostkeeper_coordinator_store.halts import Halt

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.testing import beat_of, runs
from hostkeeper_coordinator_fleet.testing_calls import Told, installer
from hostkeeper_coordinator_groups.testing import entries
from hostkeeper_coordinator_groups.testing_assign import ask_typed, serviced, set_service
from hostkeeper_coordinator_groups.testing_host_groups import World

comptime WEB: StaticString = "web"
comptime SERVES: StaticString = "the host serves the desired version 0.3.225"


def _halting(running: String, target: String, generation: Optional[UInt64]) raises -> ServiceBeat:
    """`web` as a host reports it running `running`, healthy, its update to `target` halted (`not_ready`); holding a halt of its
    own under `generation`, when it holds one."""
    var one = runs(String(WEB), running)
    var last = UpdateResult(version(target), Outcome.FAILED)
    last.phase = Optional[Phase](Phase.HALT)
    last.reason = Token.parse(String("not_ready"))
    one.last_update = Optional[UpdateResult](last^)
    if generation:
        one.local_halt = Optional[LocalHalt](LocalHalt(Token.parse(String("not_ready")), generation.value(), Optional[UInt64]()))
    return one^


def _serving_after(running: String, health: Health, last: Optional[UpdateResult]) raises -> ServiceBeat:
    """`web` as a host reports it running `running`, in `health`, with `last` as its last update."""
    var one = runs(String(WEB), running)
    one.health = health
    one.last_update = last.copy()
    return one^


def _serving(running: String, health: Health) raises -> ServiceBeat:
    """`web` as a host reports it running `running`, in `health`, its last update a success at `running`."""
    return _serving_after(running, health, Optional[UpdateResult](UpdateResult(version(running), Outcome.SUCCEEDED)))


def _answer(mut world: World, host: String, var one: ServiceBeat) raises -> Told:
    """The answer and the order for a heartbeat of `host` that lists `one` alone."""
    var listed = List[ServiceBeat]()
    listed.append(one^)
    return ask_typed(world, host, String("daemon"), beat_of(installer(), listed^))


def _halt_of(world: World) -> Optional[Halt]:
    """The halt of `web` that stands."""
    return world.rig.c.core.ops.marks(String(WEB)).halt.copy()


def _generation(world: World) -> Int:
    """The generation of `web`'s clears."""
    return Int(world.rig.c.core.ops.marks(String(WEB)).halt_generation)


def _halted_at_desired() raises -> World:
    """A world whose `d1` halted its update of `web` to 0.3.225, the version desired."""
    var world = serviced()
    set_service(world, String(WEB), "0.3.225", 8)
    _ = _answer(world, "d1", _halting("0.3.223", "0.3.225", Optional[UInt64]()))
    assert_equal(_halt_of(world).value().node_id, "d1")
    return world^


# Proves: a halt whose every report is from one host is cleared by that host's heartbeat that reports, outside an update, the desired
# version running and healthy, its last update a success at that version: one `clear_halt` by the coordinator naming the host with
# the reason that says why, and the generation counts; a host that is unhealthy, or runs another version, leaves it standing.
# Catches: a halt that holds a host that is serving the desired version, or one cleared by a host that is not.
def test_a_halt_clears_when_its_host_serves_the_desired_version() raises:
    var world = _halted_at_desired()
    _ = _answer(world, "d1", _serving("0.3.225", Health.UNHEALTHY))
    assert_true(Bool(_halt_of(world)))
    _ = _answer(world, "d1", _serving("0.3.224", Health.HEALTHY))
    assert_true(Bool(_halt_of(world)))
    assert_equal(len(entries(world.rig, "clear_halt")), 0)

    _ = _answer(world, "d1", _serving("0.3.225", Health.HEALTHY))

    assert_false(Bool(_halt_of(world)))
    assert_equal(_generation(world), 1)
    var cleared = entries(world.rig, "clear_halt")
    assert_equal(len(cleared), 1)
    assert_equal(cleared[0].by.copy(), "coordinator")
    assert_equal(cleared[0].service.value(), WEB)
    assert_equal(cleared[0].node_id.value(), "d1")
    assert_equal(cleared[0].reason.value(), SERVES)


# Proves: a halt with reports from two hosts is not cleared when one of them serves the desired version, and neither is a halt of one
# host by another host that serves it.
# Catches: a halt cleared while another host may still be running what it halted.
def test_a_halt_with_reports_of_two_hosts_is_not_cleared_by_one() raises:
    var world = _halted_at_desired()
    _ = _answer(world, "d2", _halting("0.3.223", "0.3.225", Optional[UInt64]()))
    _ = _answer(world, "d1", _serving("0.3.225", Health.HEALTHY))
    assert_true(Bool(_halt_of(world)))

    var other = _halted_at_desired()
    _ = _answer(other, "d2", _serving("0.3.225", Health.HEALTHY))
    assert_true(Bool(_halt_of(other)))
    assert_equal(len(entries(world.rig, "clear_halt")), 0)
    assert_equal(len(entries(other.rig, "clear_halt")), 0)


# Proves: a host that holds a halt of its own and serves the desired version is sent a generation past the one it holds, audited
# `clear_halt` by the coordinator with the reason, once: a second heartbeat before it has lifted issues no other.
# Catches: a host held by its own halt for a release it already runs, or a generation counted at every heartbeat.
def test_a_host_that_serves_the_desired_version_lifts_its_own_halt() raises:
    var world = serviced()
    set_service(world, String(WEB), "0.3.225", 8)

    var told = _answer(world, "d1", _halting_own("0.3.225"))

    assert_equal(_generation(world), 5)
    assert_equal(Int(told.halts.get(String(WEB)).value()), 5)
    var cleared = entries(world.rig, "clear_halt")
    assert_equal(len(cleared), 1)
    assert_equal(cleared[0].by.copy(), "coordinator")
    assert_equal(cleared[0].node_id.value(), "d1")
    assert_equal(cleared[0].reason.value(), SERVES)

    _ = _answer(world, "d1", _halting_own("0.3.225"))
    assert_equal(_generation(world), 5)
    assert_equal(len(entries(world.rig, "clear_halt")), 1)


def _halting_own(running: String) raises -> ServiceBeat:
    """`web` serving `running` healthy, held by a halt of its own at generation 4."""
    var one = _serving(running, Health.HEALTHY)
    one.local_halt = Optional[LocalHalt](LocalHalt(Token.parse(String("not_ready")), UInt64(4), Optional[UInt64]()))
    return one^


# Proves: a halt raised at the desired version in the verify phase after the cutover, whose host still runs that version healthy and
# whose last update is the failed halt-phase report, stands over several heartbeats, whatever else the last update says that is not a
# success at the desired version (a success at another target, a failure at the desired one, none): nothing is audited and no
# generation counts.
# Catches: a halt cleared because the host runs the desired version healthy while the report that raised the halt is its last
# update, which lets a host back in that an operator is to look at.
def test_a_halt_raised_at_the_desired_version_after_its_cutover_stands() raises:
    var world = _halted_at_desired()
    var failed = UpdateResult(version("0.3.225"), Outcome.FAILED)
    failed.phase = Optional[Phase](Phase.HALT)
    failed.reason = Token.parse(String("not_ready"))
    var elsewhere = UpdateResult(version("0.3.224"), Outcome.SUCCEEDED)
    for _ in range(3):
        var lasts = List[UpdateResult]()
        lasts.append(failed.copy())
        lasts.append(elsewhere.copy())
        for i in range(len(lasts)):
            var told = _answer(world, "d1", _serving_after("0.3.225", Health.HEALTHY, Optional[UpdateResult](lasts[i].copy())))
            assert_false(Bool(told.order))
            assert_true(Bool(_halt_of(world)))
        _ = _answer(world, "d1", runs(String(WEB), "0.3.225"))
        assert_true(Bool(_halt_of(world)))
    assert_equal(_generation(world), 0)
    assert_equal(len(entries(world.rig, "clear_halt")), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
