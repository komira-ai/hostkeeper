# =============================================================================
# test_halt_race_clears.mojo -- the operator's clear of a halt decided on the state it changes.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/halt_race_tests.rs that race the operator's `clear_halt`, which the groups package
# holds (the JSON route's action): a_clear_clears_the_halt_standing_when_it_is_written_not_one_read_before and
# a_clear_that_finds_the_halt_cleared_under_it_is_refused_and_counts_nothing. Each race is made to happen with `interleave` of the ops
# store, which puts another writer's state in at the start of the next change.
#
# Not ported here: the other four tests of the file. Three are the fleet package's test_halt_race_rig.mojo's:
# a_report_that_finds_another_hosts_halt_raised_under_it_is_kept_for_the_clear,
# only_the_defined_services_generations_are_told_and_the_answer_reads and
# an_acknowledgement_another_writer_ended_first_is_not_ended_again. The fourth,
# a_halt_is_raised_only_under_the_lock_every_order_is_decided_under, is ported nowhere: it reads whether the fleet's lock is held
# from inside the store's writer, a probe the fake backend has no seat for (the store's backend step, D5, which writes the ops
# file, can hold it).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Heartbeat, Outcome, Phase, Token, UpdateResult

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import ServiceOps

from hostkeeper_decide.testing import LEGACY, beat, version

from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing import one_stage_kbf, who

from hostkeeper_coordinator_groups.operate import OperateError
from hostkeeper_coordinator_groups.testing_farm import operate_json
from hostkeeper_coordinator_groups.testing_host_groups import World


def _halted_update(check: String) raises -> UpdateResult:
    """The update to 2.0 that a node's hook halted, for the reason `check`."""
    var out = UpdateResult(version("2.0"), Outcome.FAILED)
    out.phase = Optional[Phase](Phase.HALT)
    out.reason = Token.parse(check)
    return out^


def _halting() raises -> Heartbeat:
    """The heartbeat of a storage host at 1.0 whose update to 2.0 halted."""
    var out = beat("1.0")
    out.last_update = Optional[UpdateResult](_halted_update(String("disk_tainted")))
    return out^


def _halt_of(node: String) raises -> Halt:
    """The halt `node` raised with `_halting`."""
    return Halt(
        node.copy(),
        String("disk_tainted"),
        version("2.0"),
        Optional[UpdateResult](_halted_update(String("disk_tainted"))),
        HaltOrigin.HOOK,
    )


def _kbf_world() raises -> World:
    """A coordinator past the quiet start that runs kbf as the legacy service, in one stage."""
    var world = World()
    world.rig.c.core.services = one_stage_kbf()
    world.rig.c.core.legacy = Optional[String](String(LEGACY))
    return world^


def _report(mut world: World, host: String) raises:
    """The storage host `host` reports the halt of its update."""
    var seams = NoSeams()
    _ = heartbeat_with_orders(world.rig.c.core, seams, who(host, String("storage")), _halting(), TrustedRootSaid())


def _kbf(world: World) -> ServiceOps:
    return world.rig.c.core.ops.marks(String(LEGACY))


def _clear(mut world: World) raises OperateError -> AuditEntry:
    return operate_json(world, String('{"action":"clear_halt","service":"kbf","reason":"disk replaced"}'))


def _interleave(world: World, halt: Optional[Halt], var acked: List[HaltAck], generation: UInt64) raises:
    """Another writer's change, which the next change of the store reads first: it holds `halt`, `acked` and `generation`."""
    var rival = world.rig.c.core.ops.state()
    var marks = rival.marks_in(Optional[GroupName](), String(LEGACY))
    marks.halt = halt.copy()
    marks.halt_acked = acked^
    marks.halt_generation = generation
    rival.put_marks_in(Optional[GroupName](), String(LEGACY), marks^)
    world.rig.c.core.ops.interleave(rival^)


# Proves: a clear takes the halt it clears from the state it writes on, not from a read made before: two operators clear the halt of
# `s1` at once; the first clears it, and `s2` halts the service again before the second clear is written. The clear is of the halt
# standing when it is written: it names `s2`, acknowledges `s2`'s report and counts one more clear, and `s2`'s next report halts
# nothing.
# Catches: a second clear that lifts `s2`'s halt with an acknowledgement of `s1`'s old report, so that `s2`, which keeps reporting,
# halts the service once more.
def test_a_clear_clears_the_halt_standing_when_it_is_written_not_one_read_before() raises:
    var world = _kbf_world()
    _report(world, "s1")
    var acked = List[HaltAck]()
    acked.append(HaltAck.of_halt(_halt_of("s1")))
    _interleave(world, Optional[Halt](_halt_of("s2")), acked^, UInt64(1))

    var entry = _clear(world)

    assert_equal(entry.node_id.value(), "s2")
    var marks = _kbf(world)
    assert_false(Bool(marks.halt))
    assert_equal(Int(marks.halt_generation), 2)
    var found = False
    for i in range(len(marks.halt_acked)):
        if marks.halt_acked[i] == HaltAck.of_halt(_halt_of("s2")):
            found = True
    assert_true(found)
    _report(world, "s2")
    assert_false(Bool(_kbf(world).halt))  # the cleared report halted again


# Proves: the same race when nothing halted the service again: the second clear finds no halt and is refused as a clear of a service
# that is not halted is, with the text `the service is not halted`, and counts nothing: the generation stays and no `clear_halt` is
# audited.
# Catches: a clear that counts a clear that cleared nothing (agents would be told a generation no halt had).
def test_a_clear_that_finds_the_halt_cleared_under_it_is_refused_and_counts_nothing() raises:
    var world = _kbf_world()
    _report(world, "s1")
    var acked = List[HaltAck]()
    acked.append(HaltAck.of_halt(_halt_of("s1")))
    _interleave(world, Optional[Halt](), acked^, UInt64(1))

    var refused = String()
    try:
        _ = _clear(world)
    except why:
        refused = String(why)

    assert_equal(refused, "the service is not halted")
    assert_equal(Int(_kbf(world).halt_generation), 1)
    var clears = 0
    var seen = world.audit()
    for i in range(len(seen)):
        if seen[i].action == "clear_halt":
            clears += 1
    assert_equal(clears, 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
