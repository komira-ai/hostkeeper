# =============================================================================
# test_auto_force.mojo -- the forces the coordinator orders by itself: their order ids, their queue and their verdicts.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/auto_force_tests.rs asserts of auto_force.rs. Ported as
# `test_<rust_name>`: the_order_id_of_an_automatic_force_is_told_from_others and a_queued_force_is_taken_once_for_its_host (its
# last assertion, the typed `Order::Force` the queued force becomes (`into_order`), is orders.mojo's, asserted in test_orders.mojo).
#
# Added, because the Rust asserts the verdicts through a coordinator's heartbeats (readiness_restart_verdict_tests.rs and
# halt_heal_force_tests.rs): the verdicts taken out of a heartbeat, audited once for each order, and the order that is acknowledged
# whether it was audited or not, asserted on `take_order_verdicts` over the stores of a fake backend. Not ported, the heartbeat
# that carries the order and the reply that acknowledges it (test_readiness_restart_rig.mojo's and test_halt_heal_rig.mojo's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, Heartbeat, OrderId, Outcome, PackageDigest, Platform, ServiceBeat, Token, UpdateResult

from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import ops_on_fake

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.services import Services
from hostkeeper_decide.picks import Ordered
from hostkeeper_decide.testing import apt_entry, digest, id, version

from hostkeeper_coordinator_fleet.auto_force import take_order_verdicts
from hostkeeper_coordinator_fleet.auto_queue import AutoQueue, Kind, Queued, is_verdict, kind_of
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.testing_groups import PACKAGE, group_def
from hostkeeper_coordinator_fleet.testing_halts import web_says, web_services


def _report(order_id: Optional[String]) raises -> UpdateResult:
    var report = UpdateResult(version("1.0"), Outcome.SUCCEEDED)
    if order_id:
        report.order_id = OrderId.parse(order_id.value())
    return report^


def _queued(order_id: String) raises -> Queued:
    return Queued(
        version("2.0"),
        Ordered(PackageDigest.parse(digest(7)).value().copy(), Optional[PackageDigest](), apt_entry(7)),
        4,
        order_id.copy(),
    )


def _failed(order_id: String, reason: String) raises -> UpdateResult:
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.order_id = OrderId.parse(order_id)
    if len(reason.as_bytes()) > 0:
        report.reason = Token.parse(reason)
    return report^


# Proves: only `readiness-restart-` or `repair-` and a number is the order id of a force of the coordinator's own, each told from
# the other and from every other order, and the ids a kind makes are the ones it is told by.
# Catches: a prefix match that takes the verdict of another order (an operator's `force-3`, an update, a clear-record) for the
# coordinator's.
def test_the_order_id_of_an_automatic_force_is_told_from_others() raises:
    """The order id of an automatic force is told from others."""
    assert_true(Kind.of(Kind(Kind.RESTART).order_id(42)).value() == Kind(Kind.RESTART))
    assert_true(Kind.of(Kind(Kind.REPAIR).order_id(7)).value() == Kind(Kind.REPAIR))
    assert_equal(Kind(Kind.REPAIR).order_id(7), "repair-7")
    assert_equal(Kind(Kind.RESTART).order_id(42), "readiness-restart-42")
    var others = List[String]()
    others.append("readiness-restart-")
    others.append("readiness-restart-4x")
    others.append("repair-")
    others.append("repair-x")
    others.append("force-4")
    others.append("clear-record-4")
    for i in range(len(others)):
        assert_false(is_verdict(_report(Optional[String](others[i]))), others[i])
    assert_true(is_verdict(_report(Optional[String]("repair-12"))))
    assert_false(is_verdict(_report(Optional[String]())))
    assert_false(Bool(kind_of(_report(Optional[String]()))))


# Proves: a queued force is taken once, for its host, with the fields it was queued with; one queued again for the same host and
# service takes the place of the first; dropping a host's forces drops that host's alone.
# Catches: a force sent twice, one sent to another host, or one that keeps a stale generation.
def test_a_queued_force_is_taken_once_for_its_host() raises:
    """A queued force is taken once for its host."""
    var host = id("d1")
    var queue = AutoQueue()
    assert_false(Bool(queue.take(host)))
    queue.push(host, "web", _queued("repair-1"))
    queue.push(host, "web", _queued("readiness-restart-2"))
    assert_true(queue.is_queued(host, "web"))
    assert_false(queue.is_queued(id("d2"), "web"))
    assert_false(Bool(queue.take(id("d2"))))
    var taken = queue.take(host).value().copy()
    assert_equal(taken.service, "web")
    assert_equal(taken.force.order_id, "readiness-restart-2")
    assert_equal(taken.force.halt_generation, UInt64(4))
    assert_equal(taken.force.version, version("2.0"))
    assert_equal(taken.force.ordered.digest.as_str(), digest(7))
    assert_false(Bool(queue.take(host)))

    queue.push(host, "web", _queued("repair-5"))
    queue.push(id("d2"), "web", _queued("repair-6"))
    queue.drop_queued(host)
    assert_false(queue.is_queued(host, "web"))
    assert_true(queue.is_queued(id("d2"), "web"))


# Proves: the forces queued for a host are taken in the order of their services' names, the first service first.
# Catches: forces taken in the order they were queued, which a restart of the coordinator would change.
def test_the_forces_of_a_host_are_taken_by_service_name() raises:
    """The forces of a host are taken by service name."""
    var queue = AutoQueue()
    queue.push(id("d1"), "web", _queued("repair-1"))
    queue.push(id("d1"), "db", _queued("repair-2"))
    assert_equal(queue.take(id("d1")).value().service, "db")
    assert_equal(queue.take(id("d1")).value().service, "web")


# Proves: the verdict of a force of the coordinator's own is taken out of the entry of its service, whatever its outcome, and
# answered with its service and its report, and the verdict of any other order is left in the heartbeat.
# Catches: a verdict of the coordinator's own that is read by the rules that count failures of a release.
def test_the_verdict_of_an_automatic_force_is_taken_out_of_the_heartbeat() raises:
    """The verdict of an automatic force is taken out of the heartbeat."""
    var beat = web_says("1.0", Optional[UpdateResult](_failed("repair-3", "disk_full")), Health.HEALTHY)
    var taken = AutoQueue.take_verdicts(beat)
    assert_equal(len(taken), 1)
    assert_equal(taken[0].service, "web")
    assert_true(taken[0].kind == Kind(Kind.REPAIR))
    assert_equal(taken[0].report.order_id.value().as_str(), "repair-3")
    assert_false(Bool(beat.services.value()[0].last_update))
    var other = web_says("1.0", Optional[UpdateResult](_failed("force-3", "disk_full")), Health.HEALTHY)
    assert_equal(len(AutoQueue.take_verdicts(other)), 0)
    assert_true(Bool(other.services.value()[0].last_update))
    var none = Heartbeat(beat.platform, version("1.0"), Health.HEALTHY)
    assert_equal(len(AutoQueue.take_verdicts(none)), 0)


# Proves: a verdict that is not `succeeded` is audited once for its order, by the coordinator, with the action of its kind, the
# service, the host and the reason the host gave (`no_reason` when it gave none), and acknowledged each time it is reported; a
# succeeded verdict is acknowledged and audited not at all; a new order of the same host and service is audited again.
# Catches: a failed force that is never audited, one audited at every heartbeat, or a verdict left in the heartbeat.
def test_a_force_the_host_did_not_do_is_audited_once_and_always_acknowledged() raises:
    """A force the host did not do is audited once and always acknowledged."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var state = FleetState(0, QUIET_START)
    var services = web_services()
    var beat = web_says("1.0", Optional[UpdateResult](_failed("repair-3", "disk_full")), Health.HEALTHY)
    var taken = take_order_verdicts(ops, state, services, id("d1"), Optional[String](), beat)
    assert_equal(len(taken), 1)
    assert_equal(taken[0].service, "web")
    var log = ops.audit_log()
    assert_equal(len(log), 1)
    assert_equal(log[0].action, "repair_force_failed")
    assert_equal(log[0].by, "coordinator")
    assert_equal(log[0].service.value(), "web")
    assert_equal(log[0].node_id.value(), "d1")
    assert_equal(log[0].reason.value(), "disk_full")
    assert_false(Bool(log[0].host_group))

    var again = web_says("1.0", Optional[UpdateResult](_failed("repair-3", "disk_full")), Health.HEALTHY)
    assert_equal(len(take_order_verdicts(ops, state, services, id("d1"), Optional[String](), again)), 1)
    assert_equal(len(ops.audit_log()), 1)

    var restart = web_says("1.0", Optional[UpdateResult](_failed("readiness-restart-9", "")), Health.HEALTHY)
    assert_equal(len(take_order_verdicts(ops, state, services, id("d1"), Optional[String](), restart)), 1)
    log = ops.audit_log()
    assert_equal(len(log), 2)
    assert_equal(log[1].action, "readiness_restart_failed")
    assert_equal(log[1].reason.value(), "no_reason")

    var done = web_says("1.0", Optional[UpdateResult](_report(Optional[String]("repair-10"))), Health.HEALTHY)
    assert_equal(len(take_order_verdicts(ops, state, services, id("d1"), Optional[String](), done)), 1)
    assert_equal(len(ops.audit_log()), 2)


# Proves: a verdict whose audit line cannot be written is still taken out and acknowledged, is not marked audited, and is audited
# when the host reports it again.
# Catches: a heartbeat left holding the verdict of a force the coordinator ordered, or a failure lost for good by one failed write.
def test_a_verdict_that_could_not_be_audited_is_acknowledged_and_audited_again() raises:
    """A verdict that could not be audited is acknowledged and audited again."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var state = FleetState(0, QUIET_START)
    var services = web_services()
    fake.fail()
    var beat = web_says("1.0", Optional[UpdateResult](_failed("repair-3", "disk_full")), Health.HEALTHY)
    assert_equal(len(take_order_verdicts(ops, state, services, id("d1"), Optional[String](), beat)), 1)
    assert_false(Bool(beat.services.value()[0].last_update))
    assert_equal(len(ops.audit_log()), 0)
    fake.heal()
    var again = web_says("1.0", Optional[UpdateResult](_failed("repair-3", "disk_full")), Health.HEALTHY)
    assert_equal(len(take_order_verdicts(ops, state, services, id("d1"), Optional[String](), again)), 1)
    assert_equal(len(ops.audit_log()), 1)


# Proves: the audit entry of a failed force of a package made for a host group names the group.
# Catches: a failure of a group's package audited without the group, which the operator's view of the group would not show.
def test_the_audit_of_a_failed_force_of_a_groups_package_names_the_group() raises:
    """The audit of a failed force of a group's package names the group."""
    var ops = ops_on_fake(Fake(), OpsState())
    var state = FleetState(0, QUIET_START)
    var services = Services()
    services.put(group_def("farm"))
    var one = ServiceBeat(String(PACKAGE), version("1.0"), Health.HEALTHY)
    one.last_update = Optional[UpdateResult](_failed("repair-3", "disk_full"))
    var beat = Heartbeat(Platform.LINUX_X86_64, version("1.0"), Health.HEALTHY)
    var listed = List[ServiceBeat]()
    listed.append(one^)
    beat.services = Optional[List[ServiceBeat]](listed^)
    assert_equal(len(take_order_verdicts(ops, state, services, id("d1"), Optional[String](), beat)), 1)
    assert_equal(ops.audit_log()[0].host_group.value(), "farm")
    assert_equal(ops.audit_log()[0].service.value(), PACKAGE)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
