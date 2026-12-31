# =============================================================================
# test_loop_orders.mojo -- orders: to the executor once, on a worker, one at a
# time; and the wait after a heartbeat, cut short by the end of a running order.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/orders.rs and waits.rs.
# The worker is the world's `ManualDispatch`: a test runs the oldest job
# (`run_next`) or drops it as a dead worker would (`drop_next`). The wait's
# script is a `PlayedSleeper` over the world's dispatcher and step records.
#
# Not ported: `the_thread_dispatch_runs_the_job_on_a_thread_of_its_own`: the
# thread dispatch is a later step's (H20; see port_traits), and its test goes
# with it.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link.beat import ServiceFacts
from hostkeeper_link.fakes import SeenBeats, identity
from hostkeeper_link.fakes_dispatch import FakePorts, PlayedSleeper, Rig, Then
from hostkeeper_link.fakes_ports import (
    abort_of,
    forced,
    install,
    recorded,
    reply_with,
    service,
    update,
    verdict_of,
    version,
)
from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.heartbeater import Heartbeater
from hostkeeper_link.names import PackageDigest
from hostkeeper_link.order import Order, OrderResult, Outcome, Target, Verb
from hostkeeper_steps._sys import IoError
from hostkeeper_link.ports import BeatOutcome, CertState, LinkError, RecordedService
from hostkeeper_config import Version
from hostkeeper_link.words import Feature, Health


def _beat(mut heartbeater: Heartbeater[FakePorts]):
    _ = heartbeater.beat_once()


def _facts(rig: Rig, beat: Int, index: Int) -> ServiceFacts:
    return rig.world.link.beats()[beat].services[index].copy()


def _is_version(found: Optional[Version], text: String) raises -> Bool:
    return Bool(found) and found.value() == version(text)


def _strings(*lines: String) -> List[String]:
    var out = List[String]()
    for line in lines:
        out.append(line)
    return out^


def _run(rig: Rig, mut sleeper: PlayedSleeper) raises -> List[BeatOutcome]:
    """The loop over `rig` run with `sleeper` to its stop: what each heartbeat came to."""
    var seen = SeenBeats()
    var heartbeater = rig.heartbeater()
    heartbeater.run(sleeper, seen)
    return seen.outcomes()


def _sent(outcomes: List[BeatOutcome], count: Int) -> Bool:
    if len(outcomes) != count:
        return False
    for outcome in outcomes:
        if not (outcome == BeatOutcome.sent()):
            return False
    return True


# Proves an update order reaches the executor once, off the loop's thread; the loop reports it as `updating` while it runs, and
# the verdict is in the beat after it ends. Catches an order run on the loop's own thread (the loop would stop beating for the
# whole step), an order not reported as `updating` while it runs, an order run twice, and a verdict missing from the heartbeat.
def test_an_update_order_reaches_the_executor_once_and_the_verdict_is_in_the_next_beat() raises:
    var rig = Rig.new(test_tmpdir(), "orders_once")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var order = update("o-1", 1, "x", "2.0")
    rig.world.link.answer(reply_with(order))
    _beat(heartbeater)
    # Handed to a worker, not run on the loop's thread.
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_equal(len(rig.world.orders.orders()), 0)

    # While it runs the loop beats, and says what it is updating to.
    _beat(heartbeater)
    var running = _facts(rig, 1, 0)
    assert_true(_is_version(running.updating, "2.0"))
    assert_false(running.last_update)

    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    var done = _facts(rig, 2, 0)
    assert_false(done.updating)
    assert_true(done.last_update.value() == verdict_of(order, Outcome.succeeded()))
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == order)
    assert_false(rig.world.dispatch.run_next())


# Proves the same order (id and try) in two replies is started once, while it runs and after it ended, and a new try of it is
# started. Catches an order started again, while it runs or after it ended, and a new try that is not started.
def test_the_same_order_in_two_replies_is_not_run_twice() raises:
    var rig = Rig.new(test_tmpdir(), "orders_twice")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var order = update("o-1", 1, "x", "2.0")
    for _ in range(3):
        rig.world.link.answer(reply_with(order))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == order)
    assert_equal("|".join(rig.world.log.lines()), "")

    # A new try of the order is a new order.
    rig.world.link.answer(reply_with(update("o-1", 2, "x", "2.0")))
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)


# Proves a second order while one runs is not started: its verdict is `busy` and the line says which order holds the host.
# Catches a second order started while one runs (two steps at once on one host), and one dropped without a word.
def test_a_second_order_while_one_runs_is_not_started_and_is_reported_busy() raises:
    var rig = Rig.new(test_tmpdir(), "orders_busy")
    rig.install([recorded("x", "1.0"), recorded("y", "1.0")])
    var heartbeater = rig.heartbeater()
    var first = update("o-1", 1, "x", "2.0")
    var second = update("o-2", 1, "y", "3.0")
    rig.world.link.answer(reply_with(first))
    rig.world.link.answer(reply_with(second))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("order o-2 try 1 of y is not started: busy with order o-1 try 1 of x")))
    _beat(heartbeater)
    assert_true(_is_version(_facts(rig, 2, 0).updating, "2.0"))
    assert_false(_facts(rig, 2, 1).updating)
    var busy = OrderResult.busy(second, version("3.0"))
    assert_equal(String(busy.reason.value().as_str()), "busy")
    assert_true(busy.outcome == Outcome.failed())
    assert_true(_facts(rig, 2, 1).last_update.value() == busy)
    assert_true(rig.world.dispatch.run_next())
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == first)


# Proves an order whose worker dies has no verdict, is said so, and runs when the coordinator sends it again. Catches a worker
# that died with its job holding the loop forever as busy, a verdict made up for it, or its order marked as started.
def test_an_order_whose_worker_dies_has_no_verdict_and_runs_when_sent_again() raises:
    var rig = Rig.new(test_tmpdir(), "orders_dropped")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var order = update("o-1", 1, "x", "2.0")
    rig.world.link.answer(reply_with(order))
    rig.world.link.answer(reply_with(order))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.drop_next())
    assert_false(rig.world.dispatch.drop_next())
    _beat(heartbeater)
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("error: order o-1 try 1 of x ended with no verdict")))
    var beat = _facts(rig, 1, 0)
    assert_false(beat.last_update)
    assert_false(beat.updating)
    assert_true(rig.world.dispatch.run_next())
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == order)


# Proves an order that differs from the last one only in a field (version, digest, verb or service) under the same id and try
# goes to the executor, and while another runs it is answered `busy` and not started. Catches such an order being dropped as a
# resend.
def test_an_order_with_the_same_id_and_try_but_other_fields_goes_to_the_executor() raises:
    var rig = Rig.new(test_tmpdir(), "orders_conflict")
    rig.install([recorded("x", "1.0"), recorded("y", "1.0")])
    var heartbeater = rig.heartbeater()
    var first = update("o-1", 1, "x", "2.0")
    var other_version = update("o-1", 1, "x", "3.0")
    var other_digest = Order(
        first.id.copy(),
        1,
        Verb.update(Target(service("x"), version("2.0"), PackageDigest.new("0b" * 32))),
    )
    var other_verb = forced("o-1", 1, "x", "2.0")
    var other_service = update("o-1", 1, "y", "2.0")
    rig.world.link.answer(reply_with(first))
    rig.world.link.answer(reply_with(other_version))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("order o-1 try 1 of x is not started: busy with order o-1 try 1 of x")))
    assert_true(rig.world.dispatch.run_next())
    var others: List[Order] = [other_version.copy(), other_digest.copy(), other_verb.copy(), other_service.copy()]
    for order in others:
        rig.world.link.answer(reply_with(order.copy(), Feature.FORCED_V1))
        _beat(heartbeater)
        assert_equal(rig.world.dispatch.pending(), 1)
        assert_true(rig.world.dispatch.run_next())
    assert_equal(len(rig.world.orders.orders()), 5)


# Proves an order for a service the host does not have is not run and the line says so. Catches an order run for a service the
# records do not list (an order names a service the records list, never one the loop invents).
def test_an_order_for_a_service_not_installed_is_not_run() raises:
    var rig = Rig.new(test_tmpdir(), "orders_absent")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(reply_with(update("o-1", 1, "y", "2.0")))
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("order o-1 try 1 of y is not run: y is not installed on this host")))


# Proves the verdict of an order whose service left the records while it ran is said, sent at once under an entry of the
# service absent at the order's target, and sent under the service's own entry once it is listed again. Catches such a
# verdict lost or kept unsent.
def test_a_verdict_of_a_service_that_left_is_sent_under_an_absent_entry() raises:
    var rig = Rig.new(test_tmpdir(), "orders_left")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var order = update("o-1", 1, "x", "2.0")
    rig.world.link.answer(reply_with(order))
    _beat(heartbeater)
    rig.world.records.set(List[RecordedService]())
    _beat(heartbeater)
    assert_equal(len(rig.world.link.beats()[1].services), 0)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    var absent = rig.world.link.beats()[2].services.copy()
    assert_equal(len(absent), 1)
    assert_true(absent[0].name == service("x"))
    assert_true(absent[0].version == version("2.0"))
    assert_true(absent[0].health == Health.ABSENT)
    assert_true(absent[0].last_update.value() == verdict_of(order, Outcome.succeeded()))
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("order o-1 try 1 of x, which is not installed, ended succeeded: it is sent with x listed absent")))
    rig.world.records.set([recorded("x", "2.0")])
    _beat(heartbeater)
    var listed = rig.world.link.beats()[3].services.copy()
    assert_equal(len(listed), 1)
    assert_true(listed[0].health == rig.world.link.beats()[0].services[0].health)
    assert_true(listed[0].last_update.value() == verdict_of(order, Outcome.succeeded()))


# Proves a running order survives a link failure, a certificate that goes away and a record that cannot be read while it runs
# and as it ends: the verdict is sent at the first heartbeat that goes out, and the order ran once. Catches a step whose
# verdict is lost, or that is run again.
def test_a_running_order_survives_link_certificate_and_record_failures() raises:
    var rig = Rig.new(test_tmpdir(), "orders_partition")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var order = update("o-1", 1, "x", "2.0")
    rig.world.link.answer(reply_with(order))
    rig.world.link.refuse(LinkError.transport(ErrorKind.CONNECTION_RESET))
    _beat(heartbeater)
    assert_true(heartbeater.beat_once() == BeatOutcome.not_sent(LinkError.transport(ErrorKind.CONNECTION_RESET)))
    rig.world.certs.set(CertState.not_enrolled(rig.service_dir("pki")))
    assert_true(heartbeater.beat_once() == BeatOutcome.not_enrolled())
    assert_true(rig.world.dispatch.run_next())
    assert_true(heartbeater.beat_once() == BeatOutcome.not_enrolled())
    rig.world.certs.set(CertState.enrolled(identity("a")))
    rig.world.records.fail(IoError.own(IoError.OTHER, "other error"))
    assert_true(heartbeater.beat_once() == BeatOutcome.no_facts())
    rig.world.records.heal()
    rig.world.link.answer(reply_with(order))
    assert_true(heartbeater.beat_once() == BeatOutcome.sent())
    var beats = rig.world.link.beats()
    assert_true(_is_version(beats[1].services[0].updating, "2.0"))
    ref last = beats[len(beats) - 1]
    assert_false(last.services[0].updating)
    assert_true(last.services[0].last_update.value() == verdict_of(order, Outcome.succeeded()))
    assert_equal(rig.world.dispatch.pending(), 0)
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == order)


# Proves a forced order runs while `forced-v1` is advertised and its verdict is reported as forced. Catches a forced order
# refused although the reply advertises `forced-v1`, or reported as a hooked one.
def test_a_forced_order_runs_while_forced_v1_is_advertised() raises:
    var rig = Rig.new(test_tmpdir(), "orders_forced")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var order = forced("o-1", 1, "x", "1.5")
    rig.world.link.answer(reply_with(order, Feature.FORCED_V1))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    var shown = _facts(rig, 1, 0).last_update.value().copy()
    assert_true(shown.forced)
    assert_true(shown.target == version("1.5"))
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == order)


# Proves an install that ends in the wait is reported at once (the loop waits a second at a time while an order runs): the
# next heartbeat goes out after that one second, lists `x` at 2.0 with the install's verdict, and the wait after it is a whole
# period again. Catches an install whose verdict, and the service it lists, wait for the end of the period it ended in.
def test_an_order_that_ends_in_the_wait_is_reported_at_once_and_the_period_resumes() raises:
    var rig = Rig.new(test_tmpdir(), "waits_install")
    var order = install("i-1", 1, "x", "2.0")
    rig.world.link.answer(reply_with(order))
    var sleeper = PlayedSleeper(rig.world, [Then.ORDER_ENDS, Then.STOPS])

    assert_true(_sent(_run(rig, sleeper), 2))
    var waits = sleeper.waits()
    assert_equal(len(waits), 2)
    assert_equal(waits[0], 1)
    assert_equal(waits[1], 15)
    var beats = rig.world.link.beats()
    assert_equal(len(beats[0].services), 0)
    assert_equal(len(beats[1].services), 1)
    var listed = beats[1].services[0].copy()
    assert_equal(String(listed.name.as_str()), "x")
    assert_true(listed.version == version("2.0"))
    assert_false(listed.updating)
    assert_true(listed.last_update.value() == verdict_of(order, Outcome.succeeded()))


# Proves an order that outlasts the period is beaten at the period, reporting the update running, then the loop goes on waiting
# a second at a time and beats once more as soon as the update ends in the third second. Catches a loop that, waiting a second
# at a time for an order, never beats until the order ends, or waits longer than its period.
def test_an_order_that_outlasts_the_period_is_beaten_at_the_period_then_at_its_end() raises:
    var rig = Rig.new(test_tmpdir(), "waits_long")
    rig.install([recorded("x", "1.0")])
    var order = update("u-1", 1, "x", "2.0")
    rig.world.link.answer(reply_with(order))
    var script = List[Then]()
    for _ in range(15):
        script.append(Then.PASSES)
    script.append(Then.PASSES)
    script.append(Then.PASSES)
    script.append(Then.ORDER_ENDS)
    script.append(Then.STOPS)
    var sleeper = PlayedSleeper(rig.world, script^)

    assert_true(_sent(_run(rig, sleeper), 3))
    var waits = sleeper.waits()
    assert_equal(len(waits), 19)
    for i in range(18):
        assert_equal(waits[i], 1)
    assert_equal(waits[18], 15)
    var beats = rig.world.link.beats()
    assert_true(_is_version(beats[1].services[0].updating, "2.0"))
    assert_false(beats[1].services[0].last_update)
    assert_false(beats[2].services[0].updating)
    assert_true(beats[2].services[0].last_update.value() == verdict_of(order, Outcome.succeeded()))


# Proves a stop asked for in the second second of the wait for an order ends the loop with no other heartbeat. Catches a stop
# the loop does not take, or takes only at the end of the period.
def test_a_stop_in_the_wait_for_an_order_ends_the_loop_with_no_other_beat() raises:
    var rig = Rig.new(test_tmpdir(), "waits_stop")
    rig.install([recorded("x", "1.0")])
    rig.world.link.answer(reply_with(update("u-1", 1, "x", "2.0")))
    var sleeper = PlayedSleeper(rig.world, [Then.PASSES, Then.STOPS])

    assert_true(_sent(_run(rig, sleeper), 1))
    var waits = sleeper.waits()
    assert_equal(len(waits), 2)
    assert_equal(waits[0], 1)
    assert_equal(waits[1], 1)
    assert_equal(len(rig.world.link.calls()), 1)
    # The order was never run.
    assert_equal(rig.world.dispatch.pending(), 1)


# Proves a worker that died in the wait ends the wait: the loop beats at once with no verdict to send, says the order ended
# with no verdict, and waits a whole period again. Catches a worker that died with no verdict keeping the loop waiting a second
# at a time for good, or its end not said.
def test_a_worker_that_dies_in_the_wait_ends_the_wait_with_no_verdict() raises:
    var rig = Rig.new(test_tmpdir(), "waits_dies")
    rig.install([recorded("x", "1.0")])
    rig.world.link.answer(reply_with(update("u-1", 1, "x", "2.0")))
    var sleeper = PlayedSleeper(rig.world, [Then.WORKER_DIES, Then.STOPS])

    assert_true(_sent(_run(rig, sleeper), 2))
    var waits = sleeper.waits()
    assert_equal(len(waits), 2)
    assert_equal(waits[0], 1)
    assert_equal(waits[1], 15)
    var beats = rig.world.link.beats()
    assert_false(beats[1].services[0].updating)
    assert_false(beats[1].services[0].last_update)
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("error: order u-1 try 1 of x ended with no verdict")))


# Proves an abort, whose answer is logged and never sent, does not cut the wait short: with no order running, an abort of a
# listed service is handed to its own worker and the loop waits its whole period. Catches an abort that cuts the wait.
def test_an_abort_alone_does_not_cut_the_wait() raises:
    var rig = Rig.new(test_tmpdir(), "waits_abort")
    rig.install([recorded("x", "1.0")])
    rig.world.link.answer(reply_with(abort_of("a-1", "x")))
    var sleeper = PlayedSleeper(rig.world, [Then.STOPS])

    assert_true(_sent(_run(rig, sleeper), 1))
    var waits = sleeper.waits()
    assert_equal(len(waits), 1)
    assert_equal(waits[0], 15)
    # The abort is on its worker.
    assert_equal(rig.world.dispatch.pending(), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
