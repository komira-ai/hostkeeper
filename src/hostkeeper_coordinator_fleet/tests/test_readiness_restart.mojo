# =============================================================================
# test_readiness_restart.mojo -- the readiness restart: a force of the version a host runs, for a service that does not answer.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/readiness_restart_tests.rs asserts of readiness_restart.rs.
#
# Those tests run a coordinator: a rig that hears `heartbeat_with_orders` every 15 seconds and reads the `Order::Force` of the
# reply. Here the decision of one heartbeat (`readiness_restarts`) runs on a fleet state and an ops store over a fake backend,
# and what it did is read from the audit log and the queue of the forces (auto_queue.mojo), under descriptive names. The Rust
# tests, which assert the reply that carries the order, are ported in test_readiness_restart_rig.mojo,
# test_readiness_restart_cap.mojo, test_readiness_restart_reasons.mojo and test_readiness_restart_never.mojo (the header of the
# first lists the ones asserted at the decision here), and the groups package's test_group_self_heal.mojo. The Rust names, with
# what each asserts at the decision:
# an_unready_service_is_restarted_once_its_window_is_over_and_again_after_another (the audit and the queue are asserted here),
# a_heartbeat_in_the_quiet_start_opens_no_window, a_host_that_was_silent_starts_its_window_again (the tracker's, in
# test_readiness_tracker.mojo), an_unreachable_service_is_restarted, the_restarts_of_an_hour_are_capped_and_the_cap_said_once,
# a_healthy_heartbeat_starts_the_window_again, other_reasons_are_never_restarted, a_manifest_without_readiness_is_never_restarted,
# a_daemon_that_cannot_take_a_restart_is_never_sent_one, a_held_service_is_not_restarted,
# a_group_that_paused_self_healing_is_not_restarted (the groups package's test_group_self_heal.mojo),
# an_updating_or_halted_service_is_not_restarted, a_host_a_halt_saw_or_an_excluded_host_is_not_restarted,
# the_agents_own_service_is_not_restarted,
# a_queued_restart_is_dropped_for_a_heartbeat_that_cannot_carry_it, a_restart_that_cannot_be_audited_is_not_ordered,
# a_running_version_with_no_pick_is_not_restarted, a_standing_force_of_an_operator_wins_over_the_restart and
# a_restart_carries_the_generation_issued_and_raises_none; readiness_restart_verdict_tests.rs is asserted in test_auto_force.mojo.
# Not ported, and asserted in no file of this package: a_service_with_an_update_outstanding_is_not_restarted and
# a_restart_waits_behind_an_abort_and_is_sent_at_the_next_heartbeat (the reply's order queue is orders.mojo's).
# Not ported here, the reply and its order: the `abort`, the `clear_record` and the typed `Order::Force` are orders.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Agent, AgentName, Health, Heartbeat, HostId, Platform, ServiceBeat, UpdateResult, Version

from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, ops_on_fake

from hostkeeper_decide.host import Node
from hostkeeper_decide.marks import HoldMark, HoldScope, Marks
from hostkeeper_decide.picks_state import EntryReadiness, PickEntry, Release
from hostkeeper_decide.testing import apt_entry, id, version

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.halt_heal import NoForces, OperatorForces
from hostkeeper_coordinator_fleet.readiness_restart import Beating, readiness_restarts, unready, why
from hostkeeper_coordinator_fleet.testing_forces import ForceHost, forcing_state, withdraw
from hostkeeper_coordinator_fleet.testing_halts import web_services

comptime START: Int = 2000
"""The time the first heartbeat of a test is heard."""

comptime AFTER: UInt64 = 300
"""The window of the manifests of these tests, in seconds."""


struct _Standing(OperatorForces, Copyable, Movable):
    """A standing force of an operator that orders every host."""

    def __init__(out self):
        pass

    def orders(self, service: String, id: HostId) -> Bool:
        return True


def _state(max: UInt32, readiness: Bool = True, started: Int = 0) raises -> FleetState:
    """A fleet state that heard `d1` run `web` 2.0, and picks the entry of 2.0 with a readiness policy of the window `AFTER`
    and at most `max` restarts an hour."""
    var hosts = List[ForceHost]()
    hosts.append(ForceHost("d1", "daemon", "2.0"))
    var state = forcing_state(hosts, "2.0", started)
    var entry = apt_entry(7)
    if readiness:
        entry.readiness = Optional[EntryReadiness](EntryReadiness(AFTER, max))
    var release = Release()
    var entries = List[PickEntry]()
    entries.append(entry^)
    release.targets.put("linux-x86_64", entries^)
    state.fleet.picks.keep_one("web", version("2.0"), release^)
    return state^


def _beat(health: Health, reason: Optional[String], running: String = "2.0") raises -> Heartbeat:
    """A heartbeat that lists `web` at `running`, `health` for `reason`."""
    var one = ServiceBeat(String("web"), version(running), health)
    one.health_reason = reason.copy()
    var beat = Heartbeat(Platform.LINUX_X86_64, version(running), health)
    var listed = List[ServiceBeat]()
    listed.append(one^)
    beat.services = Optional[List[ServiceBeat]](listed^)
    return beat^


def _unready() raises -> Heartbeat:
    return _beat(Health.UNHEALTHY, Optional[String]("status_non_2xx"))


def _tell[
    F: OperatorForces
](ops: OpsStore[Fake], mut state: FleetState, forces: F, beat: Heartbeat, at: Int, orders: Bool = True) raises:
    """The decision of the heartbeat `beat` of `d1` heard at `at`."""
    var node = state.fleet.node(id("d1")).value().copy()
    node.seen = at
    state.fleet.note_node(id("d1"), node.copy())
    readiness_restarts(ops, state, forces, Beating(web_services(), id("d1"), beat.copy(), node^, orders, at))


def _every[
    F: OperatorForces
](ops: OpsStore[Fake], mut state: FleetState, forces: F, beat: Heartbeat, span: Tuple[Int, Int]) raises:
    """The heartbeat `beat` of `d1` every 15 seconds from the start of `span` to its end, both included, as a live host says
    it."""
    for at in range(span[0], span[1] + 1, 15):
        _tell(ops, state, forces, beat, at)


def _actions(ops: OpsStore[Fake], action: String) raises -> Int:
    var count = 0
    var log = ops.audit_log()
    for i in range(len(log)):
        if log[i].action == action:
            count += 1
    return count


# Proves: the reason a restart is audited with says how long the service was unready, why, and which restart of the hour it is
# or that the hour's restarts are used up; and a service entry is unready only when it is unhealthy for `status_non_2xx` or
# `unreachable`, is not updating and holds no halt of its own.
# Catches: a restart for a health reason a restart does not cure, or an audit line whose numbers are another's.
def test_the_reason_of_a_restart_and_what_makes_a_service_unready() raises:
    """The reason of a restart and what makes a service unready."""
    assert_equal(
        why(300, "status_non_2xx", "restart 1 of at most 3 in an hour"),
        "not ready for 300 s (status_non_2xx): restart 1 of at most 3 in an hour",
    )
    var served = _unready().services.value()[0].copy()
    assert_equal(unready(served).value(), "status_non_2xx")
    var unreachable = _beat(Health.UNHEALTHY, Optional[String]("unreachable")).services.value()[0].copy()
    assert_equal(unready(unreachable).value(), "unreachable")
    assert_false(Bool(unready(_beat(Health.UNHEALTHY, Optional[String]("slow")).services.value()[0])))
    assert_false(Bool(unready(_beat(Health.UNHEALTHY, Optional[String]()).services.value()[0])))
    assert_false(Bool(unready(_beat(Health.HEALTHY, Optional[String]("status_non_2xx")).services.value()[0])))
    var updating = served.copy()
    updating.updating = Optional[Version](version("3.0"))
    assert_false(Bool(unready(updating)))


# Proves: a service that stays unready is ordered nothing before the manifest's window is over; at the window the coordinator
# audits `readiness_restart` (by `coordinator`, naming the host and the service, with how long and which restart) and queues a
# force of the running version under the order id `readiness-restart-<n>` of that entry; the window starts again at the restart;
# at the cap of the hour it audits `readiness_restart_capped` once and queues no more.
# Catches: a restart before the window, an order not named for its audit entry, a restart that does not start the window again,
# or a cap said at every heartbeat.
def test_an_unready_service_is_restarted_once_its_window_is_over_and_the_cap_said_once() raises:
    """An unready service is restarted once its window is over and the cap said once."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var state = _state(2)
    var beat = _unready()
    _every(ops, state, NoForces(), beat, (START, START + 285))
    assert_equal(len(ops.audit_log()), 0)
    assert_false(state.autos.is_queued(id("d1"), "web"))
    _tell(ops, state, NoForces(), beat, START + 300)
    var log = ops.audit_log()
    assert_equal(len(log), 1)
    assert_equal(log[0].action, "readiness_restart")
    assert_equal(log[0].by, "coordinator")
    assert_equal(log[0].service.value(), "web")
    assert_equal(log[0].node_id.value(), "d1")
    assert_equal(log[0].reason.value(), "not ready for 300 s (status_non_2xx): restart 1 of at most 2 in an hour")
    var first = state.autos.take(id("d1")).value().copy()
    assert_equal(first.service, "web")
    assert_equal(first.force.version, version("2.0"))
    assert_equal(first.force.order_id, "readiness-restart-" + String(log[0].seq))
    assert_equal(first.force.halt_generation, UInt64(0))
    assert_true(Bool(first.force.ordered.entry.readiness))

    _every(ops, state, NoForces(), beat, (START + 315, START + 585))
    assert_equal(_actions(ops, "readiness_restart"), 1)
    _tell(ops, state, NoForces(), beat, START + 600)
    assert_equal(_actions(ops, "readiness_restart"), 2)
    assert_equal(ops.audit_log()[1].reason.value(), "not ready for 300 s (status_non_2xx): restart 2 of at most 2 in an hour")
    _ = state.autos.take(id("d1"))
    _every(ops, state, NoForces(), beat, (START + 615, START + 885))
    _tell(ops, state, NoForces(), beat, START + 900)
    assert_equal(_actions(ops, "readiness_restart_capped"), 1)
    assert_equal(
        ops.audit_log()[2].reason.value(),
        "not ready for 300 s (status_non_2xx): 2 restarts in the last hour already; no more until an hour after the oldest",
    )
    _every(ops, state, NoForces(), beat, (START + 915, START + 1500))
    assert_equal(_actions(ops, "readiness_restart_capped"), 1)
    assert_equal(_actions(ops, "readiness_restart"), 2)
    assert_false(state.autos.is_queued(id("d1"), "web"))


# Proves: the window starts at the first heartbeat after the quiet start, not in it, and a healthy heartbeat ends a window that
# was open, so the service is unready for a whole window again from the next unhealthy one.
# Catches: a window that counts the quiet start, or one that survives a healthy heartbeat.
def test_a_quiet_start_opens_no_window_and_a_healthy_heartbeat_ends_one() raises:
    """A quiet start opens no window and a healthy heartbeat ends one."""
    var ops = ops_on_fake(Fake(), OpsState())
    var quiet = _state(3, True, START - 10)
    _every(ops, quiet, NoForces(), _unready(), (START, START + 15))
    _tell(ops, quiet, NoForces(), _unready(), START + 300)
    assert_equal(len(ops.audit_log()), 0)

    var healed = _state(3)
    _every(ops, healed, NoForces(), _unready(), (START, START + 195))
    _tell(ops, healed, NoForces(), _beat(Health.HEALTHY, Optional[String]()), START + 210)
    _every(ops, healed, NoForces(), _unready(), (START + 225, START + 510))
    assert_equal(len(ops.audit_log()), 0)
    _tell(ops, healed, NoForces(), _unready(), START + 525)
    assert_equal(_actions(ops, "readiness_restart"), 1)


# Proves: a service of another reason, a manifest with no readiness policy, a running version the pick finds no entry for, and
# a daemon that did not announce `forced-v1` or whose heartbeat carries no typed orders are never restarted, a restart already
# queued for the host is not made again, and a restart queued for a heartbeat that cannot carry it is dropped.
# Catches: a restart ordered to a daemon that cannot take it, for a reason a restart does not cure, or to a build nothing names.
def test_a_service_nothing_can_restart_is_never_ordered() raises:
    """A service nothing can restart is never ordered."""
    var ops = ops_on_fake(Fake(), OpsState())
    var slow = _state(3)
    _every(ops, slow, NoForces(), _beat(Health.UNHEALTHY, Optional[String]("slow")), (START, START + 600))
    var plain = _state(3, False)
    _every(ops, plain, NoForces(), _unready(), (START, START + 600))
    var unpicked = _state(3)
    _every(ops, unpicked, NoForces(), _beat(Health.UNHEALTHY, Optional[String]("status_non_2xx"), "9.0"), (START, START + 600))
    var old = _state(3)
    withdraw(old, "d1", "forced-v1")
    _every(ops, old, NoForces(), _unready(), (START, START + 600))
    var untyped = _state(3)
    for at in range(START, START + 601, 15):
        _tell(ops, untyped, NoForces(), _unready(), at, False)
    assert_equal(len(ops.audit_log()), 0)

    var queued = _state(3)
    _every(ops, queued, NoForces(), _unready(), (START, START + 300))
    assert_true(queued.autos.is_queued(id("d1"), "web"))
    _tell(ops, queued, NoForces(), _unready(), START + 315)
    assert_true(queued.autos.is_queued(id("d1"), "web"))
    assert_equal(_actions(ops, "readiness_restart"), 1)
    _tell(ops, queued, NoForces(), _unready(), START + 330, False)
    assert_false(queued.autos.is_queued(id("d1"), "web"))


# Proves: a held service, a service of a host a halt names (raised by the host, or by an operator, or seen while it stood), a
# host under a standing force of an operator and the agent's own service are not restarted; nor is a service of a host whose
# report a halt saw.
# Catches: a restart that fights the hold, halt or force of an operator, or one that restarts the agent that sends it.
def test_a_held_halted_or_forced_service_is_not_restarted() raises:
    """A held, halted or forced service is not restarted."""
    var ops = ops_on_fake(Fake(), OpsState())
    var held = _state(3)
    var marks = Marks()
    marks.holds.append(HoldMark(String("web"), HoldScope.host("d1")))
    held.fleet.set_marks(marks^)
    _every(ops, held, NoForces(), _unready(), (START, START + 600))
    var forced = _state(3)
    _every(ops, forced, _Standing(), _unready(), (START, START + 600))
    var own = _unready()
    own.agent = Optional[Agent](Agent(AgentName.parse("web").value().copy(), version("2.0")))
    var itself = _state(3)
    _every(ops, itself, NoForces(), own, (START, START + 600))
    assert_equal(len(ops.audit_log()), 0)

    var marked = OpsState()
    var halted = ServiceOps()
    halted.halt = Optional[Halt](Halt(String("d1"), String("disk"), version("3.0"), Optional[UpdateResult](), HaltOrigin.HOOK))
    _ = marked.services.insert("web", halted^)
    var halting = ops_on_fake(Fake(), marked^)
    var by_halt = _state(3)
    _every(halting, by_halt, NoForces(), _unready(), (START, START + 600))
    assert_equal(len(halting.audit_log()), 0)

    var witnessed = OpsState()
    var seen = ServiceOps()
    seen.halt = Optional[Halt](Halt(String("d9"), String("disk"), version("3.0"), Optional[UpdateResult](), HaltOrigin.HOOK))
    seen.halt_seen.append(HaltAck(String("d1"), version("3.0"), Optional[UpdateResult]()))
    _ = witnessed.services.insert("web", seen^)
    var watching = ops_on_fake(Fake(), witnessed^)
    var by_seen = _state(3)
    _every(watching, by_seen, NoForces(), _unready(), (START, START + 600))
    assert_equal(len(watching.audit_log()), 0)


# Proves: a restart carries the halt generation the coordinator has issued for the service and raises none.
# Catches: a restart that carries a stale generation, which a daemon holding a pin would refuse, or one that raises it and so
# lifts a hold the daemon has.
def test_a_restart_carries_the_generation_issued_and_raises_none() raises:
    """A restart carries the generation issued and raises none."""
    var marked = OpsState()
    var counted = ServiceOps()
    counted.halt_generation = 4
    _ = marked.services.insert("web", counted^)
    var ops = ops_on_fake(Fake(), marked^)
    var state = _state(3)
    _every(ops, state, NoForces(), _unready(), (START, START + 300))
    assert_equal(state.autos.take(id("d1")).value().force.halt_generation, UInt64(4))
    assert_equal(ops.marks("web").halt_generation, UInt64(4))


# Proves: a restart whose audit line cannot be written orders nothing and is tried again at the next heartbeat, and a store that
# takes the write again gets the restart then.
# Catches: a restart ordered that no audit line records, or one lost for good by a failed write.
def test_a_restart_that_cannot_be_audited_is_not_ordered_and_is_tried_again() raises:
    """A restart that cannot be audited is not ordered and is tried again."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var state = _state(3)
    _every(ops, state, NoForces(), _unready(), (START, START + 285))
    fake.fail()
    _tell(ops, state, NoForces(), _unready(), START + 300)
    assert_false(state.autos.is_queued(id("d1"), "web"))
    assert_equal(len(ops.audit_log()), 0)
    fake.heal()
    _tell(ops, state, NoForces(), _unready(), START + 315)
    assert_true(state.autos.is_queued(id("d1"), "web"))
    assert_equal(_actions(ops, "readiness_restart"), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
