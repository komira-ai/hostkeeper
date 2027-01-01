# =============================================================================
# test_halt_heal.mojo -- the halts that heal: the retry of a halted host and the halt a host that serves clears.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/halt_heal_tests.rs, halt_heal_served_tests.rs and
# halt_heal_force_tests.rs assert of crates/.../halt_heal.rs. The Rust tests run a coordinator: a rig of heartbeats answered
# through `heartbeat_native`, so each test here is the Rust test of the same behaviour less its replies: `heal_halts` is what the
# coordinator does to a heartbeat before it decides, and the ops store, the audit and the answer (`Healing`: the services
# cleared and the repair forces to queue) are read directly. The rig versions are test_halt_heal_rig.mojo's (the reply that clears
# the halt), test_halt_heal_repair.mojo's (a repair force the host did not do) and the groups package's test_halt_heal_served.mojo
# and test_group_self_heal.mojo.
#
#   - state-level, one test each (the Mojo name of the quiet start's adds `_or_with_nothing_desired`):
#     a_halt_is_retried_once_when_a_newer_version_is_desired,
#     a_host_that_holds_its_own_halt_too_lifts_it_and_is_ordered_the_newer_version,
#     a_host_that_holds_only_its_own_halt_is_sent_a_generation_once,
#     a_host_whose_own_halt_is_not_known_to_be_older_is_not_retried, a_generation_that_cannot_count_further_is_not_retried,
#     a_halt_with_a_report_not_older_than_the_desired_version_stands, an_operator_halt_is_not_retried,
#     a_held_host_is_not_retried_until_the_hold_is_lifted, a_host_that_is_updating_or_not_counted_is_not_retried,
#     a_halt_is_not_healed_in_the_quiet_start, the_legacy_service_is_retried_and_a_write_that_fails_leaves_the_halt and
#     a_group_that_paused_self_healing_is_not_retried_until_it_resumes.
#   - the served rule of halt_heal_served_tests.rs is asserted in part here, by one test of the decision (the halt a host that
#     serves the desired version alone raised); its four tests are ported as tests of the answer in the groups package's
#     test_halt_heal_served.mojo.
#   - the repair force of halt_heal_force_tests.rs is asserted in part by three tests: a_retried_host_is_forced_... (which also
#     asserts the generation the clear issued, the_repair_force_carries_the_generation_that_lifts_the_hosts_own_halt's),
#     a_retried_host_that_cannot_be_forced_... (one test for a_daemon_that_cannot_be_forced_...,
#     a_heartbeat_that_carries_no_typed_order_..., a_version_with_no_entry_for_the_host_... and
#     a_standing_force_of_an_operator_wins_over_the_repair_force) and a_host_cleared_for_serving_is_not_forced.
#   - not ported here, the replies of the decision and the audit of a repair force that failed
#     (a_failed_repair_force_is_audited_and_the_host_is_then_ordered_the_update): test_halt_heal_repair.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Agent, AgentName, Health, Heartbeat, HostId, LocalHalt, Outcome, Phase, Token, UpdateResult, Version

from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, ops_on_fake

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.host import Node
from hostkeeper_decide.marks import HoldMark, HoldScope, Marks
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.settings import FailedHosts, GroupName as DecideGroup, GroupScope
from hostkeeper_decide.testing import beat, desired, id, native, role, version

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.halt import note
from hostkeeper_coordinator_fleet.halt_heal import NoForces, OperatorForces, Seen, _later, held_in, heal_halts, lift_heal
from hostkeeper_coordinator_fleet.self_heal import paused
from hostkeeper_coordinator_fleet.testing_halts import (
    daemon_node,
    halting,
    web_holds,
    web_says,
    web_services,
)

comptime WEB: StaticString = "web"
comptime NOW = QUIET_START + 100


struct _Forced(OperatorForces, Copyable, Movable):
    """An operator's force stands for every host."""

    def __init__(out self):
        pass

    def orders(self, service: String, id: HostId) -> Bool:
        return True


def _wants(text: String) raises -> SMap[Desired]:
    var out = SMap[Desired]()
    out.put(String(WEB), desired(text, 0, 0))
    return out^


def _hook_halt(fake: Fake, node: String, target: String) raises -> OpsStore[Fake]:
    """A store in which `node` has raised a halt of `web` at `target` for a hook's check."""
    var ops = ops_on_fake(fake, OpsState())
    var heard = web_says("1.0", Optional[UpdateResult](halting(target, "disk_full")), Health.HEALTHY)
    _ = note(ops, web_services(), Optional[String](), id(node), heard, daemon_node(NOW), NOW)
    return ops^


def _view_of(var beat: Heartbeat) -> Heartbeat:
    """The beat the fleet keeps of a service: the halt its entry holds is the beat's own."""
    beat.local_halt = beat.services.value()[0].local_halt.copy()
    return beat^


def _heard(host: String, heard: Heartbeat) raises -> FleetState:
    """A fleet state that has heard `heard` from `host` for `web`."""
    var state = FleetState(0, QUIET_START)
    state.record_in(String(WEB), id(host), role("daemon"), heard.copy(), NOW)
    return state^


def _heal[
    F: OperatorForces
](ops: OpsStore[Fake], state: FleetState, host: String, heard: Heartbeat, wanted: String, forces: F, node: Node, orders: Bool) raises -> List[String]:
    var made = heal_halts(ops, state, web_services(), _wants(wanted), forces, Optional[String](), id(host), heard, node, orders, NOW)
    return made.cleared.copy()


def _plain(ops: OpsStore[Fake], host: String, heard: Heartbeat, wanted: String) raises -> List[String]:
    return _heal(ops, _heard(host, heard.copy()), host, heard, wanted, NoForces(), daemon_node(NOW), False)


def _halt_of(ops: OpsStore[Fake]) -> Optional[Halt]:
    return ops.state().halt_in(Optional[GroupName](), String(WEB))


# Proves: a halt whose every report is of a version older than the one desired is cleared when the host that raised it
# reports again, audited `clear_halt` by the coordinator for that host with the reason `retried once`, the report acknowledged
# and the generation counted; the service is answered cleared, so that the caller orders the host the newer version.
# Catches: a host halted at a version that a newer release would repair that waits for an operator, or one retried for a
# version no newer than its halt.
def test_a_halt_is_retried_once_when_a_newer_version_is_desired() raises:
    """A halt is retried once when a newer version is desired."""
    var fake = Fake()
    var ops = _hook_halt(fake, "d1", "2.0")
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    var cleared = _plain(ops, "d1", heard, "3.0")
    assert_equal(len(cleared), 1)
    assert_equal(cleared[0], "web")
    assert_false(Bool(_halt_of(ops)))
    assert_equal(fake.audit()[1].action, "clear_halt")
    assert_equal(fake.audit()[1].by, "coordinator")
    assert_equal(fake.audit()[1].detail.node_id.value(), "d1")
    assert_equal(fake.audit()[1].detail.reason.value(), "retried once: 3.0 is desired, newer than 2.0, at which the host halted")
    assert_equal(ops.state().halt_generation_in(Optional[GroupName](), String(WEB)), UInt64(1))
    assert_equal(len(ops.state().halt_acked_in(Optional[GroupName](), String(WEB))), 1)


# Proves: a host that holds a halt of its own beside the standing one lifts it too: the generation issued is one past the one
# it holds, and the clear is audited as the halt's.
# Catches: a clear that counts from the coordinator's generation alone, which the host would not lift on.
def test_a_host_that_holds_its_own_halt_too_lifts_it_and_is_ordered_the_newer_version() raises:
    """A host that holds its own halt too lifts it."""
    var fake = Fake()
    var ops = _hook_halt(fake, "d1", "2.0")
    var heard = web_holds("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), 6)
    var cleared = _plain(ops, "d1", heard, "3.0")
    assert_equal(len(cleared), 1)
    assert_equal(ops.state().halt_generation_in(Optional[GroupName](), String(WEB)), UInt64(7))


# Proves: a host that holds only its own halt, of an older target, is sent a generation past it once: the clear is audited
# with no halt that stood (no node named by a halt), and the same heartbeat again, still under the generation issued, is not
# sent another.
# Catches: a generation issued at every heartbeat of a host that has not yet lifted, or none for a host that holds its own
# halt alone.
def test_a_host_that_holds_only_its_own_halt_is_sent_a_generation_once() raises:
    """A host that holds only its own halt is sent a generation once."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var heard = web_holds("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), 4)
    var first = _plain(ops, "d1", heard, "3.0")
    assert_equal(len(first), 1)
    assert_equal(ops.state().halt_generation_in(Optional[GroupName](), String(WEB)), UInt64(5))
    assert_equal(fake.audit()[0].action, "clear_halt")
    assert_equal(fake.audit()[0].detail.node_id.value(), "d1")
    var again = web_holds("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), 4)
    assert_equal(len(_plain(ops, "d1", again, "3.0")), 0)
    assert_equal(ops.state().halt_generation_in(Optional[GroupName](), String(WEB)), UInt64(5))
    assert_equal(len(fake.audit()), 1)


# Proves: a host that holds its own halt and whose last update is not a halt of an older target (it names none, or one not
# older than the desired version) is not retried, and nothing is written.
# Catches: a halt lifted for a host whose own halt is not known to be of an older version.
def test_a_host_whose_own_halt_is_not_known_to_be_older_is_not_retried() raises:
    """A host whose own halt is not known to be older is not retried."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var unknown = web_holds("1.0", Optional[UpdateResult](), 4)
    assert_equal(len(_plain(ops, "d1", unknown, "3.0")), 0)
    var same = web_holds("1.0", Optional[UpdateResult](halting("3.0", "disk_full")), 4)
    assert_equal(len(_plain(ops, "d1", same, "3.0")), 0)
    assert_equal(fake.commits(), 0)


# Proves: a host whose own halt is under the greatest generation cannot be sent a later one, so it is not retried.
# Catches: a generation that wraps to 0 and lifts nobody's hold.
def test_a_generation_that_cannot_count_further_is_not_retried() raises:
    """A generation that cannot count further is not retried."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var heard = web_holds("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), UInt64.max)
    assert_equal(len(_plain(ops, "d1", heard, "3.0")), 0)
    assert_equal(fake.commits(), 0)


# Proves: a halt with a report of a version not older than the desired one stands, even when the host that raised it halted at
# an older one.
# Catches: a halt cleared that another host's report of the very version desired still holds.
def test_a_halt_with_a_report_not_older_than_the_desired_version_stands() raises:
    """A halt with a report not older than the desired version stands."""
    var fake = Fake()
    var ops = _hook_halt(fake, "d1", "2.0")
    var other = web_says("1.0", Optional[UpdateResult](halting("3.0", "disk_full")), Health.HEALTHY)
    _ = note(ops, web_services(), Optional[String](), id("d2"), other, daemon_node(NOW), NOW)
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    assert_equal(len(_plain(ops, "d1", heard, "3.0")), 0)
    assert_true(Bool(_halt_of(ops)))
    assert_equal(len(_plain(ops, "d1", heard, "2.0")), 0)


# Proves: a halt an operator raised is never healed, whatever version is desired.
# Catches: an operator's hold on a rollout lifted by a newer release.
def test_an_operator_halt_is_not_retried() raises:
    """An operator's halt is not retried."""
    var fake = Fake()
    var state = OpsState()
    var marks = ServiceOps()
    marks.halt = Optional[Halt](Halt(String("d1"), String("operator"), version("2.0"), Optional[UpdateResult](), HaltOrigin.OPERATOR))
    _ = state.services.insert(String(WEB), marks^)
    var ops = ops_on_fake(fake, state^)
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    assert_equal(len(_plain(ops, "d1", heard, "3.0")), 0)
    assert_true(Bool(_halt_of(ops)))


# Proves: a host an operator holds the service on is not healed until the hold is lifted.
# Catches: a held host retried, which orders it an update an operator said not to.
def test_a_held_host_is_not_retried_until_the_hold_is_lifted() raises:
    """A held host is not retried until the hold is lifted."""
    var fake = Fake()
    var ops = _hook_halt(fake, "d1", "2.0")
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    var state = _heard("d1", heard.copy())
    var marks = Marks()
    marks.holds.append(HoldMark(String(WEB), HoldScope.host("d1")))
    state.fleet.set_marks(marks^)
    assert_equal(len(_heal(ops, state, "d1", heard, "3.0", NoForces(), daemon_node(NOW), False)), 0)
    assert_true(Bool(_halt_of(ops)))
    state.fleet.set_marks(Marks())
    assert_equal(len(_heal(ops, state, "d1", heard, "3.0", NoForces(), daemon_node(NOW), False)), 1)


# Proves: a host whose update of the service runs, the host of the agent's own service, a service no definition names and a
# host the service does not count are not healed.
# Catches: a halt cleared from the `last_update` of the update before the one that runs, or for a host out of the service.
def test_a_host_that_is_updating_or_not_counted_is_not_retried() raises:
    """A host that is updating or not counted is not retried."""
    var fake = Fake()
    var ops = _hook_halt(fake, "d1", "2.0")
    var running = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    running.services.value()[0].updating = Optional[Version](version("3.0"))
    assert_equal(len(_plain(ops, "d1", running, "3.0")), 0)
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    var storage = daemon_node(NOW)
    storage.role = "storage"
    assert_equal(len(_heal(ops, _heard("d1", heard.copy()), "d1", heard, "3.0", NoForces(), storage, False)), 0)
    var unknown = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    unknown.services.value()[0].name = "other"
    assert_equal(len(_plain(ops, "d1", unknown, "3.0")), 0)
    assert_true(Bool(_halt_of(ops)))


# Proves: nothing is healed while the coordinator is quiet after its start, and a service with no desired state is left.
# Catches: a halt cleared in the quiet start (the coordinator has not heard the hosts that would outvote it), or for a
# service nothing is desired for.
def test_a_halt_is_not_healed_in_the_quiet_start_or_with_nothing_desired() raises:
    """A halt is not healed in the quiet start or with nothing desired."""
    var fake = Fake()
    var ops = _hook_halt(fake, "d1", "2.0")
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    var state = FleetState(NOW - 1, QUIET_START)
    assert_equal(len(_heal(ops, state, "d1", heard, "3.0", NoForces(), daemon_node(NOW), False)), 0)
    var none = heal_halts(ops, _heard("d1", heard.copy()), web_services(), SMap[Desired](), NoForces(), Optional[String](), id("d1"), heard, daemon_node(NOW), False, NOW)
    assert_equal(len(none.cleared), 0)
    assert_true(Bool(_halt_of(ops)))


# Proves: the legacy service (the top of the heartbeat) is retried as a listed one is, and a clear that cannot be written
# leaves the halt standing and the service uncleared.
# Catches: a halt of the legacy service never healed, or a halt dropped in memory while the file still holds it.
def test_the_legacy_service_is_retried_and_a_write_that_fails_leaves_the_halt() raises:
    """The legacy service is retried and a write that fails leaves the halt."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var top = beat("1.0")
    top.last_update = Optional[UpdateResult](halting("2.0", "disk_full"))
    _ = note(ops, web_services(), Optional[String](String(WEB)), id("d1"), top, daemon_node(NOW), NOW)
    assert_true(Bool(_halt_of(ops)))
    var state = FleetState(0, QUIET_START)
    state.record_in(String(WEB), id("d1"), role("daemon"), top.copy(), NOW)
    fake.fail()
    var failed = heal_halts(ops, state, web_services(), _wants("3.0"), NoForces(), Optional[String](String(WEB)), id("d1"), top, daemon_node(NOW), False, NOW)
    assert_equal(len(failed.cleared), 0)
    assert_true(Bool(_halt_of(ops)))
    fake.heal()
    var healed = heal_halts(ops, state, web_services(), _wants("3.0"), NoForces(), Optional[String](String(WEB)), id("d1"), top, daemon_node(NOW), False, NOW)
    assert_equal(len(healed.cleared), 1)
    assert_false(Bool(_halt_of(ops)))


# Proves: a group that paused self-healing is not healed until it resumes, and a definition of no group is never paused by a
# policy.
# Catches: a paused group's halt cleared by the retry.
def test_a_group_that_paused_self_healing_is_not_retried_until_it_resumes() raises:
    """A group that paused self-healing is not retried until it resumes."""
    var def_ = web_services().get(String(WEB)).value().copy()
    var state = FleetState(0, QUIET_START)
    assert_false(paused(def_, state, id("d1")))
    def_.scope = Optional[GroupScope](GroupScope(DecideGroup(_checked="farm"), Optional[Int](), 1, FailedHosts.STOP, True))
    assert_true(paused(def_, state, id("d1")))
    def_.scope = Optional[GroupScope](GroupScope(DecideGroup(_checked="farm"), Optional[Int](), 1, FailedHosts.STOP, False))
    assert_false(paused(def_, state, id("d1")))


# Proves: a host that serves the desired version, healthy, whose last update succeeded at it, has the halt it alone raised
# cleared with the reason that it serves the desired version; a halt another host reported too stays, and so does one the host
# has not yet reached.
# Catches: a halt cleared that another host still sits under, or one cleared before the host serves the desired version.
def test_a_host_that_serves_the_desired_version_clears_the_halt_it_alone_raised() raises:
    """A host that serves the desired version clears the halt it alone raised."""
    var fake = Fake()
    var ops = _hook_halt(fake, "d1", "3.0")
    var served = UpdateResult(version("3.0"), Outcome.SUCCEEDED)
    var heard = web_says("3.0", Optional[UpdateResult](served.copy()), Health.HEALTHY)
    var shared = _hook_halt(Fake(), "d1", "3.0")
    var other = web_says("1.0", Optional[UpdateResult](halting("3.0", "disk_full")), Health.HEALTHY)
    _ = note(shared, web_services(), Optional[String](), id("d2"), other, daemon_node(NOW), NOW)
    assert_equal(len(_plain(shared, "d1", heard, "3.0")), 0)
    assert_true(Bool(_halt_of(shared)))
    var behind = web_says("2.0", Optional[UpdateResult](served.copy()), Health.HEALTHY)
    assert_equal(len(_plain(_hook_halt(Fake(), "d1", "3.0"), "d1", behind, "3.0")), 0)
    var unhealthy = web_says("3.0", Optional[UpdateResult](served.copy()), Health.UNHEALTHY)
    assert_equal(len(_plain(_hook_halt(Fake(), "d1", "3.0"), "d1", unhealthy, "3.0")), 0)
    var cleared = _plain(ops, "d1", web_says("3.0", Optional[UpdateResult](served.copy()), Health.HEALTHY), "3.0")
    assert_equal(len(cleared), 1)
    assert_equal(fake.audit()[1].detail.reason.value(), "the host serves the desired version 3.0")
    assert_false(Bool(_halt_of(ops)))


# Proves: the highest generation any host holds a halt of the service under is read from the hosts the fleet keeps, and none
# when no host holds one.
# Catches: a generation read from one host alone, which a clear counted past would not reach another's.
def test_the_highest_generation_a_host_holds_is_read_from_the_fleet() raises:
    """The highest generation a host holds is read from the fleet."""
    var state = FleetState(0, QUIET_START)
    assert_false(Bool(held_in(state, String(WEB))))
    state.record_in(String(WEB), id("d1"), role("daemon"), _view_of(web_holds("1.0", Optional[UpdateResult](), 3)), NOW)
    state.record_in(String(WEB), id("d2"), role("daemon"), _view_of(web_holds("1.0", Optional[UpdateResult](), 8)), NOW)
    state.record_in(String(WEB), id("d3"), role("daemon"), web_says("1.0", Optional[UpdateResult](), Health.HEALTHY), NOW)
    assert_equal(held_in(state, String(WEB)).value(), UInt64(8))


# Proves: the generation a lift issues is one past the host's own when no halt of the coordinator stands for it, never below
# the one issued, and none at the greatest.
# Catches: a host's own halt lifted on a generation not above the one it holds.
def test_a_hosts_own_halt_is_lifted_one_generation_past_it() raises:
    """A host's own halt is lifted one generation past it."""
    var marks = ServiceOps()
    marks.halt_generation = 2
    assert_false(Bool(lift_heal(marks, False, Optional[UInt64](1), Optional[UInt64](1))))
    assert_false(Bool(lift_heal(marks, False, Optional[UInt64](), Optional[UInt64]())))
    assert_false(Bool(lift_heal(marks, False, Optional[UInt64](UInt64.max), Optional[UInt64](UInt64.max))))
    var lifted = lift_heal(marks, False, Optional[UInt64](5), Optional[UInt64](5))
    assert_false(lifted.value().is_standing())
    assert_equal(marks.halt_generation, UInt64(6))


def _forced_node() -> Node:
    var node = daemon_node(NOW)
    node.features.append("forced-v1")
    return node^


def _retried_world(fake: Fake) raises -> OpsStore[Fake]:
    return _hook_halt(fake, "d1", "2.0")


def _repair_state(heard: Heartbeat) raises -> FleetState:
    """A fleet state that has heard `heard` from `d1`, picked by native releases for the desired `3.0`."""
    var state = _heard("d1", heard)
    state.fleet = native(state.fleet, _wants("3.0"))
    return state^


# Proves: a retried host that can be sent a typed order, announced `forced-v1`, no standing force of an operator orders and
# the pick finds an entry for is answered a repair force of the desired version with the generation the clear issued and the
# order id `repair-<n>`, n the number of the `clear_halt` entry.
# Catches: a retried host ordered the update where it could have been forced, or a repair force that carries no generation
# (a host that holds its own halt would refuse it).
def test_a_retried_host_is_forced_to_the_desired_version_with_the_generation_the_clear_issued() raises:
    """A retried host is forced to the desired version with the generation the clear issued."""
    var fake = Fake()
    var ops = _retried_world(fake)
    var heard = web_holds("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), 4)
    var made = heal_halts(ops, _repair_state(heard), web_services(), _wants("3.0"), NoForces(), Optional[String](), id("d1"), heard, _forced_node(), True, NOW)
    assert_equal(len(made.cleared), 1)
    assert_equal(len(made.repairs), 1)
    var repair = made.repairs[0].copy()
    assert_equal(repair.service, "web")
    assert_equal(repair.version, version("3.0"))
    assert_equal(repair.halt_generation, UInt64(5))
    assert_equal(repair.order_id(), String("repair-", fake.audit()[1].seq))
    assert_equal(fake.audit()[1].detail.reason.value(), "retried once by a force: 3.0 is desired, newer than 2.0, at which the host halted")


# Proves: a retried host is not forced, only cleared (to be ordered the update), when its daemon did not announce `forced-v1`,
# the heartbeat carries no typed order, the pick has no entry of the version for it, or a standing force of an operator orders
# it; the service is cleared in each.
# Catches: a repair force sent to a daemon that cannot take one, over a transport that cannot carry it, with nothing to carry,
# or over an operator's own force.
def test_a_retried_host_that_cannot_be_forced_is_cleared_and_ordered_the_update() raises:
    """A retried host that cannot be forced is cleared and ordered the update."""
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    var old = heal_halts(_retried_world(Fake()), _repair_state(heard), web_services(), _wants("3.0"), NoForces(), Optional[String](), id("d1"), heard, daemon_node(NOW), True, NOW)
    assert_equal(len(old.cleared), 1)
    assert_equal(len(old.repairs), 0)
    var json_beat = heal_halts(_retried_world(Fake()), _repair_state(heard), web_services(), _wants("3.0"), NoForces(), Optional[String](), id("d1"), heard, _forced_node(), False, NOW)
    assert_equal(len(json_beat.cleared), 1)
    assert_equal(len(json_beat.repairs), 0)
    var no_entry = heal_halts(_retried_world(Fake()), _heard("d1", heard.copy()), web_services(), _wants("3.0"), NoForces(), Optional[String](), id("d1"), heard, _forced_node(), True, NOW)
    assert_equal(len(no_entry.cleared), 1)
    assert_equal(len(no_entry.repairs), 0)
    var ordered = heal_halts(_retried_world(Fake()), _repair_state(heard), web_services(), _wants("3.0"), _Forced(), Optional[String](), id("d1"), heard, _forced_node(), True, NOW)
    assert_equal(len(ordered.cleared), 1)
    assert_equal(len(ordered.repairs), 0)


# Proves: a host cleared for serving the desired version (not retried) is never sent a repair force.
# Catches: a force of the version the host already runs.
def test_a_host_cleared_for_serving_is_not_forced() raises:
    """A host cleared for serving is not forced."""
    var served = UpdateResult(version("3.0"), Outcome.SUCCEEDED)
    var heard = web_says("3.0", Optional[UpdateResult](served^), Health.HEALTHY)
    var made = heal_halts(_hook_halt(Fake(), "d1", "3.0"), _repair_state(heard), web_services(), _wants("3.0"), NoForces(), Optional[String](), id("d1"), heard, _forced_node(), True, NOW)
    assert_equal(len(made.cleared), 1)
    assert_equal(len(made.repairs), 0)


# Proves: the target of a host's own halt is the target of its last update only when that is a failure in the `halt` phase: a
# success, a failure of another phase, and no last update name none.
# Catches: a host's own halt read as of a target its last update did not halt at (the retry would clear a halt it never saw).
def test_the_target_of_a_hosts_own_halt_is_that_of_a_failed_update_in_the_halt_phase() raises:
    """The target of a host's own halt is that of a failed update in the halt phase."""
    var held = Optional[LocalHalt](LocalHalt(Optional[Token](), UInt64(1), Optional[UInt64]()))
    var halted = Seen(version("1.0"), Health.HEALTHY, held.copy(), Optional[UpdateResult](halting("2.0", "disk_full")))
    assert_equal(halted.local_target().value(), version("2.0"))
    var done = Seen(version("1.0"), Health.HEALTHY, held.copy(), Optional[UpdateResult](UpdateResult(version("2.0"), Outcome.SUCCEEDED)))
    assert_false(Bool(done.local_target()))
    var other = UpdateResult(version("2.0"), Outcome.FAILED)
    other.phase = Optional[Phase](Phase.BEFORE_COMMIT)
    assert_false(Bool(Seen(version("1.0"), Health.HEALTHY, held.copy(), Optional[UpdateResult](other^)).local_target()))
    assert_false(Bool(Seen(version("1.0"), Health.HEALTHY, held.copy(), Optional[UpdateResult]()).local_target()))
    assert_false(Bool(Seen(version("1.0"), Health.HEALTHY, Optional[LocalHalt](), Optional[UpdateResult](halting("2.0", "disk_full"))).local_target()))


# Proves: the later of two optional generations is the greater, and none is the least.
# Catches: a clear that counts past the lesser of the generation a host holds and the one the fleet holds.
def test_the_later_of_two_generations_is_the_greater_and_none_is_the_least() raises:
    """The later of two generations is the greater and none is the least."""
    assert_false(Bool(_later(Optional[UInt64](), Optional[UInt64]())))
    assert_equal(_later(Optional[UInt64](), Optional[UInt64](UInt64(3))).value(), UInt64(3))
    assert_equal(_later(Optional[UInt64](UInt64(4)), Optional[UInt64]()).value(), UInt64(4))
    assert_equal(_later(Optional[UInt64](UInt64(5)), Optional[UInt64](UInt64(5))).value(), UInt64(5))
    assert_equal(_later(Optional[UInt64](UInt64(6)), Optional[UInt64](UInt64(2))).value(), UInt64(6))
    assert_equal(_later(Optional[UInt64](UInt64(2)), Optional[UInt64](UInt64(7))).value(), UInt64(7))


# Proves: the service of the agent itself is never healed: a heartbeat that comes from the agent named `web` heals no halt of
# `web`, though the halt is older than the version desired.
# Catches: a halt of the updater's own service cleared and retried, which would update the updater from under itself.
def test_the_service_of_the_agent_itself_is_not_healed() raises:
    """The service of the agent itself is not healed."""
    var fake = Fake()
    var ops = _hook_halt(fake, "d1", "2.0")
    var heard = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    assert_equal(len(_plain(ops, "d1", heard.copy(), "3.0")), 1)
    var own = _hook_halt(Fake(), "d1", "2.0")
    var agent = web_says("1.0", Optional[UpdateResult](halting("2.0", "disk_full")), Health.HEALTHY)
    var named = AgentName.parse("web")
    agent.agent = Optional[Agent](Agent(named.take(), version("1.0")))
    assert_equal(len(_plain(own, "d1", agent, "3.0")), 0)
    assert_true(Bool(_halt_of(own)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
