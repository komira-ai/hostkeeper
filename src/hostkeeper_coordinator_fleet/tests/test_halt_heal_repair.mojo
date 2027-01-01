# =============================================================================
# test_halt_heal_repair.mojo -- a repair force the host did not do, as the replies and the audit of its heartbeats.
# =============================================================================
#
# The port of a_failed_repair_force_is_audited_and_the_host_is_then_ordered_the_update of
# crates/hostkeeper-coordinator/src/halt_heal_force_tests.rs: a host forced to the desired version in the reply that cleared its halt
# reports that the force failed (the verdict carries its order id); the coordinator audits it once and orders the host the update.
# The other tests of that file are test_halt_heal.mojo's (the repair force the decision queues) and test_halt_heal_rig.mojo's (the
# reply that clears the halt).
#
# Not ported: nothing of the test.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import OrderId, Outcome, Phase, ServiceBeat, Token, UpdateResult

from hostkeeper_coordinator_store.halts import Halt
from hostkeeper_coordinator_store.host_groups import GroupName

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import WEB, Rig, beat_of, runs, web_rig
from hostkeeper_coordinator_fleet.testing_calls import Told, ask_typed, entries, installer, marks_of_service, set_web


def _halting(running: String, target: String) raises -> ServiceBeat:
    """web as the host reports it running `running`, healthy, its update to `target` halted (`not_ready`)."""
    var one = runs(String(WEB), running)
    var last = UpdateResult(version(target), Outcome.FAILED)
    last.phase = Optional[Phase](Phase.HALT)
    last.reason = Token.parse(String("not_ready"))
    one.last_update = Optional[UpdateResult](last^)
    return one^


def _answer(mut rig: Rig, var one: ServiceBeat) raises -> Told:
    """The reply, the order and the generations told for a heartbeat of d1 that lists `one`."""
    var services = List[ServiceBeat]()
    services.append(one^)
    return ask_typed(rig, String("d1"), String("daemon"), beat_of(installer(), services^))


def _halt_of(rig: Rig) -> Optional[Halt]:
    return marks_of_service(rig, String(WEB)).halt.copy()


# Proves: a repair force the host did not do is audited `repair_force_failed` by the coordinator with the host, the service and the
# verdict's reason, once however often the host sends it; its verdict raises no halt and stands for nothing; the host is then
# ordered the update of the desired version as any host is; the verdict is acknowledged (the reply tells the generation).
# Catches: a failed repair that is never told to an operator, one that halts the host again before the update is tried, or one
# audited at every heartbeat.
def test_a_failed_repair_force_is_audited_and_the_host_is_then_ordered_the_update() raises:
    """A failed repair force is audited and the host is then ordered the update."""
    var rig = web_rig()
    set_web(rig, String("0.3.224"), 7)
    _ = _answer(rig, _halting(String("0.3.223"), String("0.3.224")))
    assert_true(Bool(_halt_of(rig)))
    set_web(rig, String("0.3.225"), 8)

    var forced = _answer(rig, _halting(String("0.3.223"), String("0.3.224")))
    assert_true(Bool(forced.order))
    assert_equal(forced.order.value().kind, Order.FORCE)
    var order_id = forced.order.value().order_id.copy()

    for _ in range(2):
        var failed = _halting(String("0.3.223"), String("0.3.225"))
        var report = UpdateResult(version("0.3.225"), Outcome.FAILED)
        report.phase = Optional[Phase](Phase.HALT)
        report.reason = Token.parse(String("not_ready"))
        report.order_id = Optional[OrderId](OrderId(_checked=order_id.copy()))
        report.order_try = Optional[UInt64](UInt64(1))
        failed.last_update = Optional[UpdateResult](report^)
        var told = _answer(rig, failed^)
        assert_true(Bool(told.order))
        assert_equal(told.order.value().kind, Order.UPDATE)
        assert_equal(told.order.value().version.value().as_str(), "0.3.225")
        assert_equal(told.halts.get(String(WEB)).value(), 1)
        assert_false(Bool(_halt_of(rig)))

    var said = entries(rig, String("repair_force_failed"))
    assert_equal(len(said), 1)
    assert_equal(said[0].by, "coordinator")
    assert_equal(said[0].service.value(), String(WEB))
    assert_equal(said[0].node_id.value(), "d1")
    assert_equal(said[0].reason.value(), "not_ready")
    assert_equal(rig.core.ops.state().halt_generation_in(Optional[GroupName](), String(WEB)), 1)
    assert_equal(len(entries(rig, String("halt"))), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
