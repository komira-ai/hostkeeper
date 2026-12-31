# =============================================================================
# test_loop_resend.mojo -- the verdict of an order: in every heartbeat until the
# coordinator acknowledges it by order id and try, and again after a restart.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/resend.rs.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link.fakes_dispatch import FakePorts, Rig
from hostkeeper_link.fakes_ports import (
    denied,
    recorded,
    reference,
    reply_of,
    reply_with,
    service,
    update,
    verdict_of,
    version,
)
from hostkeeper_link.heartbeater import Heartbeater
from hostkeeper_link.heartbeater_take import ACKED_KEPT
from hostkeeper_link.order import Acknowledged, Order, OrderRef, OrderResult, Outcome, Reply
from hostkeeper_link.ports import RecordedService
from hostkeeper_link.words import Feature


def _beat(mut heartbeater: Heartbeater[FakePorts]):
    _ = heartbeater.beat_once()


def _acknowledging_of(name: String, var refs: List[OrderRef]) raises -> Reply:
    """A reply acknowledging `refs`, each as a verdict about service `name`."""
    var reply = Reply()
    for order in refs:
        reply.acknowledged.append(Acknowledged(service(name), order.copy()))
    return reply^


def _acknowledging(var refs: List[OrderRef]) raises -> Reply:
    """A reply acknowledging `refs`, each as a verdict about service `x`."""
    return _acknowledging_of("x", refs^)


def _last_update(rig: Rig, beat: Int) -> Optional[OrderResult]:
    return rig.world.link.beats()[beat].services[0].last_update.copy()


def _is(found: Optional[OrderResult], expected: OrderResult) -> Bool:
    return Bool(found) and found.value() == expected


def _kept(var base: RecordedService, result: OrderResult) -> RecordedService:
    """`base` with `result` as the verdict its step record keeps."""
    base.last_result = Optional[OrderResult](result.copy())
    return base^


def _reading(var order: Optional[Order], var refs: List[OrderRef]) raises -> Reply:
    """A reply of a coordinator that reads the verdict it acknowledged as standing (`verdict-acks-v1`), with `order` and
    acknowledging `refs` of service `x`."""
    var reply = _acknowledging(refs^)
    reply.order = order^
    reply.features = [Feature.VERDICT_ACKS_V1]
    return reply^


def _run_then(
    rig: Rig, mut heartbeater: Heartbeater[FakePorts], order: Order, var acknowledged: List[OrderRef]
) raises:
    """Runs `order` and the heartbeat that takes its verdict, whose reply acknowledges `acknowledged`."""
    rig.world.link.answer(reply_with(order))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(_acknowledging(acknowledged^))
    _beat(heartbeater)


# Proves a verdict is resent until the reply names its order id and its try. Catches a verdict that stops on any
# acknowledgement, on one of another try or another order, or never stops.
def test_a_verdict_is_resent_until_acknowledged_by_order_id_and_try() raises:
    var rig = Rig.new(test_tmpdir(), "resend_ack")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var order = update("o-1", 1, "x", "2.0")
    var expected = verdict_of(order, Outcome.succeeded())
    rig.world.link.answer(reply_with(order))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())

    # Beat 1 carries it; its reply acknowledges another try of the order.
    rig.world.link.answer(_acknowledging([reference("o-1", 2)]))
    _beat(heartbeater)
    # Beat 2 carries it; its reply acknowledges another order with the same try.
    rig.world.link.answer(_acknowledging([reference("o-2", 1)]))
    _beat(heartbeater)
    # Beat 3 carries it; its reply acknowledges it.
    rig.world.link.answer(_acknowledging([reference("o-2", 1), reference("o-1", 1)]))
    _beat(heartbeater)
    # Beats 4 and 5 do not.
    _beat(heartbeater)
    _beat(heartbeater)
    for beat in range(1, 4):
        assert_true(_is(_last_update(rig, beat), expected))
    assert_false(_last_update(rig, 4))
    assert_false(_last_update(rig, 5))


# Proves an acknowledgement is matched by service too: two services can each have `o-1` try 1, and an acknowledgement naming
# `y` does not stop the verdict of `x`; the one naming `x` does. Catches an acknowledgement matched by order id and try alone.
def test_an_acknowledgement_of_another_service_does_not_stop_this_services_verdict() raises:
    var rig = Rig.new(test_tmpdir(), "resend_ack_service")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var order = update("o-1", 1, "x", "2.0")
    var expected = verdict_of(order, Outcome.succeeded())
    rig.world.link.answer(reply_with(order))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())

    rig.world.link.answer(_acknowledging_of("y", [reference("o-1", 1)]))
    _beat(heartbeater)
    rig.world.link.answer(_acknowledging_of("x", [reference("o-1", 1)]))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_true(_is(_last_update(rig, 1), expected))
    assert_true(_is(_last_update(rig, 2), expected))
    assert_false(_last_update(rig, 3))


# Proves a new loop over the same step records resends the verdict the record kept, and stops once it is acknowledged, though
# the record still holds it; the records are told once. Catches a verdict lost with the daemon's memory.
def test_a_verdict_survives_a_daemon_restart_and_is_resent() raises:
    var rig = Rig.new(test_tmpdir(), "resend_restart")
    var order = update("o-1", 1, "x", "2.0")
    var kept = verdict_of(order, Outcome.failed())
    rig.install([_kept(recorded("x", "1.0"), kept)])
    var first = rig.heartbeater()
    _beat(first)
    _ = first^

    var second = rig.heartbeater()
    var reply = Reply()
    reply.order = Optional[Order](order.copy())
    reply.acknowledged.append(Acknowledged(service("x"), reference("o-1", 1)))
    rig.world.link.answer(reply^)
    _beat(second)
    _beat(second)
    assert_true(_is(_last_update(rig, 0), kept))
    assert_true(_is(_last_update(rig, 1), kept))
    assert_false(_last_update(rig, 2))
    # The records are told, once, so a record that keeps the verdict to report stops.
    var told = rig.world.records.acknowledged_calls()
    assert_equal(len(told), 1)
    assert_true(told[0][0] == service("x"))
    assert_true(told[0][1] == reference("o-1", 1))
    # The coordinator's resend of the order goes to the executor, which answers it from its record (the try rules are the
    # executor's); the loop has no memory of it to answer with.
    assert_equal(rig.world.dispatch.pending(), 1)


# Proves every verdict of a service is sent until acknowledged: a `busy` answer then the verdict of the running order in one
# heartbeat period, and two verdicts of finished orders; the newest is sent, and once it is counted the one before it is.
# Catches a verdict lost because another came for the same service before it was counted.
def test_every_verdict_of_a_service_is_sent_until_acknowledged() raises:
    var rig = Rig.new(test_tmpdir(), "resend_several")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var first = update("o-1", 1, "x", "2.0")
    var second = update("o-2", 1, "x", "3.0")
    rig.world.link.answer(reply_with(first))
    rig.world.link.answer(reply_with(second))
    _beat(heartbeater)
    _beat(heartbeater)
    # The busy answer to the second, then the first's verdict, before the next heartbeat.
    assert_true(rig.world.dispatch.run_next())
    var done = verdict_of(first, Outcome.succeeded())
    var busy = OrderResult.busy(second, version("3.0"))
    rig.world.link.answer(_acknowledging([reference("o-1", 1)]))
    _beat(heartbeater)
    rig.world.link.answer(_acknowledging([reference("o-2", 1)]))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_true(_is(_last_update(rig, 2), done))
    assert_true(_is(_last_update(rig, 3), busy))
    assert_false(_last_update(rig, 4))

    # Two finished orders, neither counted: the newer first, then the older.
    var third = update("o-3", 1, "x", "3.0")
    var fourth = update("o-4", 1, "x", "4.0")
    rig.world.link.answer(reply_with(third))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(reply_with(fourth))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(_acknowledging([reference("o-4", 1)]))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_true(_is(_last_update(rig, 6), verdict_of(third, Outcome.succeeded())))
    assert_true(_is(_last_update(rig, 7), verdict_of(fourth, Outcome.succeeded())))
    assert_true(_is(_last_update(rig, 8), verdict_of(third, Outcome.succeeded())))


# Proves that to a coordinator that advertises `verdict-acks-v1` the verdicts of a service go oldest first, each until it is
# acknowledged, so the newest is the last heard. Catches the newest verdict heard before an older one by a coordinator that
# keeps the last verdict it acknowledged as the host's report (an older verdict would stand in place of the newest).
def test_to_a_coordinator_that_keeps_the_last_ack_verdicts_go_oldest_first() raises:
    var rig = Rig.new(test_tmpdir(), "resend_oldest_first")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var third = update("o-3", 1, "x", "3.0")
    var fourth = update("o-4", 1, "x", "4.0")
    rig.world.link.answer(_reading(Optional[Order](third.copy()), List[OrderRef]()))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(_reading(Optional[Order](fourth.copy()), List[OrderRef]()))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(_reading(Optional[Order](), [reference("o-3", 1)]))
    _beat(heartbeater)
    rig.world.link.answer(_reading(Optional[Order](), [reference("o-4", 1)]))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_true(_is(_last_update(rig, 2), verdict_of(third, Outcome.succeeded())))
    assert_true(_is(_last_update(rig, 3), verdict_of(fourth, Outcome.succeeded())))
    assert_false(_last_update(rig, 4))


# Proves the newest goes first while no reply has advertised `verdict-acks-v1`, and the reply that first advertises it and
# acknowledges the newest ends the older one too, so it is never heard after it. Catches an older verdict sent after the newest
# was acknowledged by a coordinator that keeps the last ack.
def test_an_ack_of_the_newest_ends_the_older_verdicts_of_its_service() raises:
    var rig = Rig.new(test_tmpdir(), "resend_older_ended")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var third = update("o-3", 1, "x", "3.0")
    var fourth = update("o-4", 1, "x", "4.0")
    rig.world.link.answer(reply_with(third))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(reply_with(fourth))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(_reading(Optional[Order](), [reference("o-4", 1)]))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_true(_is(_last_update(rig, 2), verdict_of(fourth, Outcome.succeeded())))
    assert_false(_last_update(rig, 3))


# Proves verdicts acknowledged newest first are not sent again when the service leaves and returns with its record, and that
# past `ACKED_KEPT` acknowledgements the oldest is forgotten and a record still holding it is sent once more. Catches an
# acknowledgement of an older verdict replacing the one remembered for the step record's newer verdict.
def test_verdicts_acknowledged_newest_first_are_not_sent_again_when_the_service_returns() raises:
    var rig = Rig.new(test_tmpdir(), "resend_ack_order")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var first = update("o-1", 1, "x", "2.0")
    var second = update("o-2", 1, "x", "3.0")
    _run_then(rig, heartbeater, first, List[OrderRef]())
    _run_then(rig, heartbeater, second, [reference("o-2", 1)])
    rig.world.link.answer(_acknowledging([reference("o-1", 1)]))
    _beat(heartbeater)
    var back = _kept(recorded("x", "3.0"), verdict_of(second, Outcome.succeeded()))
    rig.world.records.set(List[RecordedService]())
    _beat(heartbeater)
    rig.world.records.set([back^])
    _beat(heartbeater)
    assert_true(_is(_last_update(rig, 3), verdict_of(second, Outcome.succeeded())))
    assert_true(_is(_last_update(rig, 4), verdict_of(first, Outcome.succeeded())))
    assert_equal(len(rig.world.link.beats()[5].services), 0)
    assert_false(_last_update(rig, 6))


# Proves past `ACKED_KEPT` acknowledgements the oldest is forgotten: a record still holding the newest of them sends nothing,
# one holding the forgotten verdict sends it once more (the coordinator counts it once). Catches an acknowledgement memory that
# never forgets, or one that forgets the newest.
def test_the_oldest_acknowledgement_past_the_bound_is_forgotten() raises:
    var rig = Rig.new(test_tmpdir(), "resend_ack_bound")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var orders = List[Order]()
    for n in range(1, ACKED_KEPT + 2):
        orders.append(update("o-" + String(n), 1, "x", "2.0"))
    for order in orders:
        _run_then(rig, heartbeater, order, [order.reference()])
    var checks = List[Int]()
    checks.append(1)
    checks.append(0)
    for which in checks:
        var order = orders[which].copy()
        rig.world.records.set(List[RecordedService]())
        _beat(heartbeater)
        rig.world.records.set([_kept(recorded("x", "2.0"), verdict_of(order, Outcome.succeeded()))])
        _beat(heartbeater)
        var beats = rig.world.link.beats()
        var sent = beats[len(beats) - 1].services[0].last_update.copy()
        if which == 1:
            assert_false(sent)
        else:
            assert_true(_is(sent, verdict_of(orders[0], Outcome.succeeded())))


# Proves an acknowledgement the step records could not keep is logged with the order and the error, and the verdict is not
# sent again in this run. Catches an acknowledgement the records could not keep passing in silence, or stopping the loop.
def test_an_acknowledgement_the_records_cannot_keep_is_logged() raises:
    var rig = Rig.new(test_tmpdir(), "resend_unkept")
    var order = update("o-1", 1, "x", "2.0")
    var kept = verdict_of(order, Outcome.succeeded())
    rig.install([_kept(recorded("x", "1.0"), kept)])
    rig.world.records.fail_acknowledged(denied())
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(_acknowledging([reference("o-1", 1)]))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_false(_last_update(rig, 1))
    var lines = rig.world.log.lines()
    var expected: List[String] = ["error: the acknowledgement of order o-1 try 1 of x is not kept: permission denied"]
    assert_equal("|".join(lines), "|".join(expected))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
