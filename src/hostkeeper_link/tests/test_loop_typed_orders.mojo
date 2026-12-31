# =============================================================================
# test_loop_typed_orders.mojo -- the orders of the gRPC route beside the update:
# `install`, `uninstall` and `abort`, as the loop hands them to the executor and
# reports them.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/typed_orders.rs. The
# executor of a test is a list of `SinkRule`s (see fakes_ports): the first rule
# an order matches gives its verdict.
# =============================================================================

from hostkeeper_hook import Phase
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link.beat import Observed, ServiceFacts
from hostkeeper_link.fakes_dispatch import FakePorts, Rig, START_UNIX, World
from hostkeeper_link.fakes_ports import (
    FakeSink,
    SinkRule,
    abort_of,
    install,
    reason,
    recorded,
    reply_with,
    service,
    uninstall,
    update,
    verdict,
    verdict_of,
    version,
)
from hostkeeper_link.heartbeater import Heartbeater
from hostkeeper_link.names import Reason
from hostkeeper_link.order import OrderResult, Outcome, Verb
from hostkeeper_link.ports import RecordedService
from hostkeeper_link.words import Feature, Health, Liveness


def _beat(mut heartbeater: Heartbeater[FakePorts]):
    _ = heartbeater.beat_once()


def _strings(*lines: String) -> List[String]:
    var out = List[String]()
    for line in lines:
        out.append(line)
    return out^


def _verdicts(rig: Rig) -> List[OrderResult]:
    """Every verdict the heartbeats carried, in order."""
    var out = List[OrderResult]()
    for beat in rig.world.link.beats():
        for facts in beat.services:
            if facts.last_update:
                out.append(facts.last_update.value().copy())
    return out^


def _executor(var abort_answer: SinkRule) -> FakeSink:
    """An executor under which an `abort` answers `abort_answer` and every other order fails in the halt phase, each naming
    the version the loop gave."""
    var sink = FakeSink.answering(abort_answer^.for_verb(Verb.ABORT))
    sink.add(SinkRule(Outcome.failed()).halting().because("aborted_by_operator"))
    return sink^


# Proves an install runs for a service the host does not list, with its own target, and its verdict goes out in the next
# heartbeat under an entry of the service absent at the install's target, then under the service's own entry once the records
# list it. Catches an install refused for its service not being installed, one whose verdict names another version, and a
# verdict kept unsent because the service was not listed when it ended.
def test_an_install_runs_for_a_service_the_host_does_not_list_and_its_verdict_is_sent_at_once() raises:
    var rig = Rig.new(test_tmpdir(), "typed_install")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var order = install("install-1", 1, "web", "2.0")
    rig.world.link.answer(reply_with(order))
    rig.world.link.answer(reply_with(order))
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_true(rig.world.dispatch.run_next())
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == order)
    var targets = rig.world.orders.targets()
    assert_equal(len(targets), 1)
    assert_true(targets[0] == version("2.0"))

    # The ended install is not run again for the same order, and its verdict is sent at once.
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    var listed = rig.world.link.beats()[1].services.copy()
    assert_equal(len(listed), 2)
    assert_true(listed[0] == rig.world.link.beats()[1].services[0])
    assert_true(listed[0].name == service("x"))
    var absent = ServiceFacts(
        service("web"),
        version("2.0"),
        Health.ABSENT,
        last_update=Optional[OrderResult](verdict_of(order, Outcome.succeeded())),
        observed=Optional[Observed](Observed(Liveness.ABSENT)),
    )
    assert_true(listed[1] == absent)
    rig.install([recorded("web", "2.0"), recorded("x", "1.0")])
    _beat(heartbeater)
    var after = rig.world.link.beats()[2].services.copy()
    assert_equal(len(after), 2)
    assert_true(after[0].name == service("web"))
    assert_true(after[0].health != Health.ABSENT)
    assert_true(after[0].last_update.value() == verdict_of(order, Outcome.succeeded()))
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("order install-1 try 1 of web, which is not installed, ended succeeded: it is sent with web listed absent")))


# Proves an uninstall that succeeded leaves no verdict (the service is gone from the heartbeat, which is the report), the
# executor is given the listed version, the success is logged, and the failed update before it is dropped with the service.
# Catches an uninstall whose verdict names no version or another one than the service runs, an uninstall that succeeded but is
# still reported, and earlier verdicts of the gone service sent when it comes back.
def test_an_uninstall_that_succeeded_leaves_no_verdict_and_takes_the_services_verdicts_with_it() raises:
    var sink = FakeSink.answering(SinkRule(Outcome.succeeded()).for_verb(Verb.UNINSTALL))
    sink.add(SinkRule(Outcome.failed()))
    var rig = Rig.with_world(test_tmpdir(), "typed_uninstall", World.with_orders(sink^))
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var failed = update("o-1", 1, "x", "2.0")
    var removal = uninstall("uninstall-1", 1, "x")
    rig.world.link.answer(reply_with(failed))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(reply_with(removal))
    _beat(heartbeater)
    assert_true(rig.world.link.beats()[1].services[0].last_update.value() == verdict_of(failed, Outcome.failed()))
    assert_true(rig.world.dispatch.run_next())
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 2)
    assert_true(ran[0] == failed)
    assert_true(ran[1] == removal)
    var targets = rig.world.orders.targets()
    assert_true(targets[0] == version("2.0"))
    assert_true(targets[1] == version("1.0"))

    rig.install(List[RecordedService]())
    _beat(heartbeater)
    assert_equal(len(rig.world.link.beats()[2].services), 0)
    rig.install([recorded("x", "3.0")])
    _beat(heartbeater)
    assert_false(rig.world.link.beats()[3].services[0].last_update)
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("order uninstall-1 try 1 uninstalled x")))


# Proves a failed uninstall is sent, failed, naming the version the heartbeat listed. Catches a failed uninstall reported as
# done, or with a version the service does not run.
def test_a_failed_uninstall_is_reported_at_the_version_the_service_runs() raises:
    var world = World.with_orders(FakeSink.answering(SinkRule(Outcome.failed())))
    var rig = Rig.with_world(test_tmpdir(), "typed_uninstall_failed", world^)
    rig.install([recorded("x", "1.4")])
    var heartbeater = rig.heartbeater()
    var removal = uninstall("uninstall-1", 1, "x")
    rig.world.link.answer(reply_with(removal))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    var report = rig.world.link.beats()[1].services[0].last_update.value().copy()
    assert_true(report == verdict(removal, version("1.4"), Outcome.failed()))
    assert_equal("|".join(rig.world.log.lines()), "")


# Proves an uninstall of a service the host does not list is not run and is logged with no verdict, and an uninstall sent
# while another order runs is `busy` at the version listed. Catches an unlisted uninstall given to the executor (it has no
# version to report), and one started beside a running order.
def test_an_uninstall_of_an_unlisted_service_is_not_run_and_one_while_busy_is_busy() raises:
    var rig = Rig.new(test_tmpdir(), "typed_uninstall_refused")
    rig.install([recorded("x", "1.0"), recorded("y", "4.2")])
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(reply_with(uninstall("uninstall-1", 1, "web")))
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)

    var running = update("o-1", 1, "x", "2.0")
    var removal = uninstall("uninstall-2", 1, "y")
    rig.world.link.answer(reply_with(running))
    rig.world.link.answer(reply_with(removal))
    _beat(heartbeater)
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_true(rig.world.link.beats()[3].services[1].last_update.value() == OrderResult.busy(removal, version("4.2")))
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings(
            "order uninstall-1 try 1 of web is not run: web is not installed on this host",
            "order uninstall-2 try 1 of y is not started: busy with order o-1 try 1 of x",
        )))


# Proves an abort goes to a worker of its own at once beside the update it stops, with the running update's target; its answer
# is logged; the update's halt is the verdict the next heartbeat carries, and no heartbeat carries one of the abort. Catches an
# abort answered `busy` while its update runs, an abort run on the loop's thread, and an abort's answer sent as a verdict in
# place of the update's.
def test_an_abort_runs_beside_the_update_it_stops_and_the_update_reports_the_halt() raises:
    var sink = _executor(SinkRule(Outcome.failed()).because("aborted_by_operator"))
    var rig = Rig.with_world(test_tmpdir(), "typed_abort", World.with_orders(sink^))
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var running = update("o-1", 1, "x", "2.0")
    var stop = abort_of("abort-7", "x")
    rig.world.link.answer(reply_with(running))
    rig.world.link.answer(reply_with(stop, Feature.HALT_V1))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 2)
    assert_equal(len(rig.world.orders.orders()), 0)
    assert_equal("|".join(rig.world.log.lines()), "")

    assert_true(rig.world.dispatch.run_next())
    assert_true(rig.world.dispatch.run_next())
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 2)
    assert_true(ran[0] == running)
    assert_true(ran[1] == stop)
    var targets = rig.world.orders.targets()
    assert_true(targets[0] == version("2.0"))
    assert_true(targets[1] == version("2.0"))
    _beat(heartbeater)
    var halted = verdict_of(running, Outcome.failed())
    halted.phase = Optional[Phase](Phase.HALT)
    halted.reason = Optional[Reason](reason("aborted_by_operator"))
    var seen = _verdicts(rig)
    assert_equal(len(seen), 1)
    assert_true(seen[0] == halted)
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("order abort-7 try 1 of x answered failed: aborted_by_operator")))


# Proves an abort with no order of the loop running goes to the executor at the listed version and its answer, with its
# detail, is only logged, and an abort of a service the loop neither runs nor lists is not run and is logged. Catches an abort
# dropped (the executor may still hold a step of the service), given a version the service does not run, or sent as a verdict.
def test_an_abort_with_nothing_running_goes_to_the_executor_unless_the_service_is_unknown() raises:
    var sink = _executor(SinkRule(Outcome.failed()).because("nothing_running").saying("no order of x runs"))
    var rig = Rig.with_world(test_tmpdir(), "typed_abort_idle", World.with_orders(sink^))
    rig.install([recorded("x", "1.3")])
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(reply_with(abort_of("abort-1", "x")))
    rig.world.link.answer(reply_with(abort_of("abort-2", "web")))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_true(rig.world.dispatch.run_next())
    var targets = rig.world.orders.targets()
    assert_equal(len(targets), 1)
    assert_true(targets[0] == version("1.3"))
    _beat(heartbeater)
    assert_equal(len(_verdicts(rig)), 0)
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings(
            "order abort-2 try 1 of web is not run: no order of web runs and it is not installed on this host",
            "order abort-1 try 1 of x answered failed: nothing_running (no order of x runs)",
        )))


# Proves an abort answered with no reason and no detail is logged as its outcome alone. Catches a plain answer logged with
# words it does not have.
def test_an_abort_answered_with_no_reason_is_logged_as_its_outcome() raises:
    var rig = Rig.new(test_tmpdir(), "typed_abort_plain")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(reply_with(abort_of("abort-1", "x")))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("order abort-1 try 1 of x answered succeeded")))


# Proves an install of a listed service goes to the executor at its own version, and one that arrives while another order runs
# is `busy` at its own version. Catches an install held back by the rule for orders of services not installed when its service
# is listed, and one started beside a running order.
def test_an_install_of_a_listed_service_runs_and_one_while_busy_is_busy() raises:
    var rig = Rig.new(test_tmpdir(), "typed_install_listed")
    rig.install([recorded("web", "1.0"), recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var listed = install("install-1", 1, "web", "2.0")
    var busy = install("install-2", 1, "x", "3.0")
    rig.world.link.answer(reply_with(listed))
    rig.world.link.answer(reply_with(busy))
    _beat(heartbeater)
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_true(rig.world.dispatch.run_next())
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == listed)
    assert_true(rig.world.orders.targets()[0] == version("2.0"))
    assert_true(rig.world.link.beats()[2].services[1].last_update.value() == OrderResult.busy(busy, version("3.0")))


# Proves a deferred uninstall is reported at the version the service runs and the same uninstall sent again while the deferral
# stands is not run. Catches a deferred uninstall dropped like a succeeded one, or one sent again before its retry time.
def test_a_deferred_uninstall_is_reported_and_not_run_again_before_its_retry_time() raises:
    var sink = FakeSink.answering(SinkRule(Outcome.deferred(600)).because("drain_bound"))
    var rig = Rig.with_world(test_tmpdir(), "typed_uninstall_deferred", World.with_orders(sink^))
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var removal = uninstall("uninstall-1", 1, "x")
    var again = uninstall("uninstall-1", 2, "x")
    rig.world.link.answer(reply_with(removal, Feature.DEFERRED_V1))
    rig.world.link.answer(reply_with(again, Feature.DEFERRED_V1))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == removal)
    var report = rig.world.link.beats()[1].services[0].deferred.copy()
    assert_true(report and report.value().target == version("1.0"))
    var until = String(START_UNIX + 600)
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("order uninstall-1 try 2 of x is not run: deferred until unix second " + until)))


# Proves an abort of one service is given that service's own listed version, not the target of another service's running
# order, and each of two arrivals of it goes to the executor. Catches an abort given the target of another service's order, and
# an abort sent twice run once only by the loop (the executor owns the answer to a resend).
def test_an_abort_of_another_service_names_its_own_version_and_each_arrival_runs() raises:
    var rig = Rig.new(test_tmpdir(), "typed_abort_other")
    rig.install([recorded("x", "1.0"), recorded("y", "4.2")])
    var heartbeater = rig.heartbeater()
    var stop = abort_of("abort-1", "y")
    rig.world.link.answer(reply_with(update("o-1", 1, "x", "2.0")))
    rig.world.link.answer(reply_with(stop))
    rig.world.link.answer(reply_with(stop))
    _beat(heartbeater)
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 3)
    while rig.world.dispatch.run_next():
        pass
    var targets = rig.world.orders.targets()
    assert_equal(len(targets), 3)
    assert_true(targets[0] == version("2.0"))
    assert_true(targets[1] == version("4.2"))
    assert_true(targets[2] == version("4.2"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
