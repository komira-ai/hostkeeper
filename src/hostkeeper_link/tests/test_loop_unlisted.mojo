# =============================================================================
# test_loop_unlisted.mojo -- the verdict of a service the step records do not
# list, and the `clear_record` order.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/unlisted.rs and
# clear_record.rs. A verdict of an install that ended before it placed anything
# (a refusal writes no record), or of a service that left the records while its
# order ran, is sent at once under an entry of the service absent at the
# verdict's target, until the coordinator acknowledges it; nothing is listed for
# an unlisted service with no verdict. The deferral file the loop writes is read
# back as the compact JSON the loop writes (the Rust tests read it as a value).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import ServiceName
from hostkeeper_steps._sys import join, lstat, read_text
from libc.path_calls import FileKind

from hostkeeper_link.beat import Observed, ServiceFacts
from hostkeeper_link.deferral import DEFERRAL_FILE
from hostkeeper_link.fakes_dispatch import FakePorts, Rig, START_UNIX, World
from hostkeeper_link.fakes_ports import (
    FakeSink,
    SinkRule,
    clear_record,
    install,
    recorded,
    reply_of,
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
from hostkeeper_link.order import Acknowledged, Order, OrderResult, Outcome, Reply, Verb
from hostkeeper_link.ports import RecordedService
from hostkeeper_link.words import Feature, Health, Liveness


def _beat(mut heartbeater: Heartbeater[FakePorts]):
    _ = heartbeater.beat_once()


def _strings(*lines: String) -> List[String]:
    var out = List[String]()
    for line in lines:
        out.append(line)
    return out^


def _entry(rig: Rig, at: Int, name: String) raises -> Optional[ServiceFacts]:
    """The entry of `name` in heartbeat `at`, if it lists one."""
    var wanted = service(name)
    for facts in rig.world.link.beats()[at].services:
        if facts.name == wanted:
            return Optional[ServiceFacts](facts.copy())
    return Optional[ServiceFacts]()


def _acknowledging(name: String, result: OrderResult, features: List[Feature]) raises -> Reply:
    var reply = Reply()
    reply.acknowledged.append(Acknowledged(service(name), result.order.copy()))
    reply.features = features.copy()
    return reply^


def _absent(last_update: Optional[OrderResult]) raises -> ServiceFacts:
    """What the loop lists for `web` while only an install's verdict says anything of it."""
    return ServiceFacts(
        service("web"),
        version("2.0"),
        Health.ABSENT,
        last_update=last_update.copy(),
        observed=Optional[Observed](Observed(Liveness.ABSENT)),
    )


def _refusing() -> FakeSink:
    """An executor that refuses every order the way the daemon refuses an install that conflicts with a placed path: failed
    before the commit, `path_conflict`, naming the version the loop gave."""
    return FakeSink.answering(SinkRule(Outcome.failed()).because("path_conflict"))


# Proves the refusal of an install is sent in the next heartbeat under `web` absent at the install's target, the same until the
# coordinator acknowledges it; then `web` is still listed absent there, with no verdict, which the coordinator reads as still
# reporting the one it acknowledged; once the records list `web` the absent entry goes. Catches the verdict of a refused install
# never reaching the coordinator, and an absent entry that goes with its verdict (the coordinator would then hear nothing of the
# service, forget the failure and order the same install again).
def test_a_refused_install_is_sent_until_acknowledged_and_its_absent_entry_stays_until_listed() raises:
    var rig = Rig.with_world(test_tmpdir(), "unlisted_refused", World.with_orders(_refusing()))
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var order = install("install-hk", 1, "web", "2.0")
    rig.world.link.answer(reply_with(order))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    var refused = verdict_of(order, Outcome.failed())
    refused.reason = Optional[Reason](Reason.new("path_conflict"))
    rig.world.link.answer(Reply())
    _beat(heartbeater)
    rig.world.link.answer(_acknowledging("web", refused, List[Feature]()))
    _beat(heartbeater)
    _beat(heartbeater)
    rig.install([recorded("web", "2.0"), recorded("x", "1.0")])
    _beat(heartbeater)

    for at in range(1, 3):
        assert_true(_entry(rig, at, "web").value() == _absent(Optional[OrderResult](refused.copy())))
    assert_true(_entry(rig, 3, "web").value() == _absent(Optional[OrderResult]()))
    var listed = _entry(rig, 4, "web").value().copy()
    assert_true(listed.health != Health.ABSENT)
    assert_false(listed.last_update)
    assert_equal(len(rig.world.link.beats()[4].services), 2)


# Proves a `busy` answer to an install of a service the records do not list is sent: an install of `web` that comes while an
# update of `x` runs is answered `busy`, and the next heartbeat lists `web` absent at the install's target with that answer.
# Catches a `busy` answer kept unsent for a service the records do not list.
def test_a_busy_answer_to_an_install_of_an_unlisted_service_is_sent() raises:
    var rig = Rig.new(test_tmpdir(), "unlisted_busy")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var running = update("o-1", 1, "x", "2.0")
    var refused = install("install-1", 1, "web", "3.0")
    rig.world.link.answer(reply_with(running))
    rig.world.link.answer(reply_with(refused))
    _beat(heartbeater)
    _beat(heartbeater)
    _beat(heartbeater)
    var web = _entry(rig, 2, "web").value().copy()
    assert_true(web.version == version("3.0"))
    assert_true(web.health == Health.ABSENT)
    assert_true(web.last_update.value() == OrderResult.busy(refused, version("3.0")))


# Proves an unlisted service with no verdict is not listed: while the install runs, and before it, the heartbeat lists only the
# installed services. Catches an absent entry built for a service with nothing to say, or one whose order still runs.
def test_an_unlisted_service_with_no_verdict_is_not_listed() raises:
    var rig = Rig.new(test_tmpdir(), "unlisted_none")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(reply_with(install("install-1", 1, "web", "2.0")))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    for at in range(2):
        assert_false(_entry(rig, at, "web"))


def _deferred_install_is_sent(features: List[Feature], deferred: Bool, name: String) raises:
    var sink = FakeSink.answering(SinkRule(Outcome.deferred(600)).because("drain_bound"))
    var rig = Rig.with_world(test_tmpdir(), name, World.with_orders(sink^))
    rig.install([recorded("x", "1.0")])
    rig.make_service_dir("web")
    var heartbeater = rig.heartbeater()
    var order = install("install-1", 1, "web", "2.0")
    rig.world.link.answer(reply_of(Optional[Order](order.copy()), features))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    var web = _entry(rig, 1, "web").value().copy()
    var sent = web.last_update.value().copy()
    assert_true(sent.order == order.reference())
    assert_equal(sent.outcome.kind == Outcome.DEFERRED, deferred)
    if deferred:
        assert_true(web.deferred.value().target == version("2.0"))
    else:
        assert_false(web.deferred)


# Proves a deferred install is sent with its deferral only when the coordinator reads one: with `deferred-v1` the entry carries
# the verdict and the deferral of its target; without it, the verdict shaped as a failure and no deferral. Catches an absent
# entry that drops the deferral of a deferred install, or a deferral sent to a coordinator that did not ask for it.
def test_a_deferred_install_is_sent_with_its_deferral_only_when_the_coordinator_reads_one() raises:
    _deferred_install_is_sent([Feature.DEFERRED_V1], True, "unlisted_deferred_true")
    _deferred_install_is_sent(List[Feature](), False, "unlisted_deferred_false")


# Proves the verdicts of an unlisted service go oldest first to a coordinator that advertises `verdict-acks-v1`: a `busy`
# answer to an install that came while another order ran, and that order's own verdict, the next once the first is
# acknowledged. Catches the order of verdicts lost for an unlisted service.
def test_the_verdicts_of_an_unlisted_service_go_oldest_first_with_verdict_acks() raises:
    var rig = Rig.new(test_tmpdir(), "unlisted_order")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var first = install("install-1", 1, "web", "2.0")
    var second = install("install-2", 1, "web", "3.0")
    var acks: List[Feature] = [Feature.VERDICT_ACKS_V1]
    rig.world.link.answer(reply_with(first, Feature.VERDICT_ACKS_V1))
    rig.world.link.answer(reply_with(second, Feature.VERDICT_ACKS_V1))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    var busy = OrderResult.busy(second, version("3.0"))
    rig.world.link.answer(_acknowledging("web", busy, acks))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_true(_entry(rig, 2, "web").value().last_update.value() == busy)
    assert_true(_entry(rig, 3, "web").value().last_update.value() == verdict_of(first, Outcome.succeeded()))


def _fetch_failing_once() -> FakeSink:
    """An executor that defers try 1 of every order `fetch_failed` for 60 seconds, as the daemon defers an install whose fetch
    failed, and lets every later try succeed."""
    return FakeSink.answering(SinkRule(Outcome.deferred(60)).to_try(1).because("fetch_failed"))


# Proves the deferral of a first install that cannot be written because the service has no step-record directory yet is
# written when the verdict is sent, in a new directory of `web`, owner only; try 2 is not run before the retry time and is run
# at it; once the records list `web`, the heartbeat carries try 2's verdict to a coordinator that advertises `verdict-acks-v1`
# (which never acknowledges a deferral: it is sent as no verdict), and the deferral is gone. The log holds the line of each
# try's verdict and the held try's line, and nothing else. Catches a deferral said at every heartbeat, and a first install not
# tried again after its retry time.
def test_a_first_install_deferred_before_it_has_a_directory_is_written_and_tried_again() raises:
    var rig = Rig.with_world(test_tmpdir(), "unlisted_first_install_deferred", World.with_orders(_fetch_failing_once()))
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var features: List[Feature] = [Feature.DEFERRED_V1, Feature.VERDICT_ACKS_V1]
    var first = install("install-1", 1, "web", "2.0")
    var second = install("install-1", 2, "web", "2.0")
    rig.world.link.answer(reply_of(Optional[Order](first.copy()), features))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(reply_of(Optional[Order](), features))
    _beat(heartbeater)

    var dir = rig.service_dir("web")
    var file = join(dir, DEFERRAL_FILE)
    var written = read_text(file)
    assert_equal(
        written,
        '{"target":"2.0","reason":"fetch_failed","retry_after_unix":' + String(START_UNIX + 60) + "}",
    )
    var stat = lstat(dir)
    assert_true(stat)
    assert_equal(stat.value().mode & 0o777, 0o700)
    var web = _entry(rig, 1, "web").value().copy()
    assert_true(web.health == Health.ABSENT)
    assert_equal(web.deferred.value().retry_after_secs, 60)

    rig.world.link.answer(reply_of(Optional[Order](second.copy()), features))
    _beat(heartbeater)
    # Held until the retry time.
    assert_equal(rig.world.dispatch.pending(), 0)
    rig.world.clock.advance(60)
    rig.world.link.answer(reply_of(Optional[Order](second.copy()), features))
    _beat(heartbeater)
    # Try 2 runs at the retry time.
    assert_true(rig.world.dispatch.run_next())
    rig.install([recorded("web", "2.0"), recorded("x", "1.0")])
    rig.world.link.answer(reply_of(Optional[Order](), features))
    _beat(heartbeater)

    var listed = _entry(rig, 4, "web").value().copy()
    assert_true(listed.health == Health.HEALTHY)
    assert_true(listed.last_update.value() == verdict_of(second, Outcome.succeeded()))
    assert_false(listed.deferred)
    # Try 2's verdict ends the deferral.
    assert_false(lstat(file))
    var lines = _strings(
        "order install-1 try 1 of web, which is not installed, ended deferred: fetch_failed: it is sent with web listed absent",
        "order install-1 try 2 of web is not run: deferred until unix second " + String(START_UNIX + 60),
        # Try 2's verdict is taken before the heartbeat reads the records that list `web`.
        "order install-1 try 2 of web, which is not installed, ended succeeded: it is sent with web listed absent",
    )
    assert_true(rig.world.log.lines() == lines)


def _cleared() -> SinkRule:
    """The answer of an executor that set the record aside: succeeded, `record_cleared`."""
    return SinkRule(Outcome.succeeded()).for_verb(Verb.CLEAR_RECORD).because("record_cleared")


# Proves a `clear_record` goes to a worker with the version the step records list; the heartbeat while it waits there lists the
# service with nothing `updating` and no verdict; the next heartbeat carries its verdict under its own id and try, and nothing
# is logged. Catches a `clear_record` dropped by the loop, run on the loop's own thread, given a version the service does not
# run, reported as an update of that version while it waits, or answered with no verdict.
def test_a_clear_record_runs_as_an_order_and_its_verdict_names_the_version_the_service_runs() raises:
    var rig = Rig.with_world(test_tmpdir(), "clear_record_verdict", World.with_orders(FakeSink.answering(_cleared())))
    rig.install([recorded("x", "1.3")])
    var heartbeater = rig.heartbeater()
    var order = clear_record("clear-record-4", "x")
    rig.world.link.answer(reply_with(order))
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_equal(len(rig.world.orders.orders()), 0)

    _beat(heartbeater)
    var waiting = rig.world.link.beats()[1].services[0].copy()
    assert_false(waiting.updating)
    assert_false(waiting.last_update)

    assert_true(rig.world.dispatch.run_next())
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 1)
    assert_true(ran[0] == order)
    assert_true(rig.world.orders.targets()[0] == version("1.3"))
    _beat(heartbeater)
    var reported = rig.world.link.beats()[2].services[0].copy()
    assert_false(reported.updating)
    var expected = verdict(order, version("1.3"), Outcome.succeeded())
    expected.reason = Optional[Reason](Reason.new("record_cleared"))
    assert_true(reported.last_update.value() == expected)
    assert_equal("|".join(rig.world.log.lines()), "")


# Proves a `clear_record` that arrives while an update of its service runs is not started and is answered `busy` at the
# version listed, which the next heartbeat carries, and one of a service the records do not list is not run; each is logged.
# Catches a `clear_record` started beside an order that runs, or given to the executor for a service the host does not list.
def test_a_clear_record_waits_its_turn_and_is_not_run_for_a_service_the_host_does_not_list() raises:
    var rig = Rig.new(test_tmpdir(), "clear_record_busy")
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var running = update("o-1", 1, "x", "2.0")
    var behind = clear_record("clear-record-5", "x")
    rig.world.link.answer(reply_with(running))
    rig.world.link.answer(reply_with(behind))
    rig.world.link.answer(reply_with(clear_record("clear-record-6", "web")))
    _beat(heartbeater)
    _beat(heartbeater)
    _beat(heartbeater)

    assert_equal(rig.world.dispatch.pending(), 1)
    assert_equal(len(rig.world.orders.orders()), 0)
    assert_true(rig.world.link.beats()[2].services[0].last_update.value() == OrderResult.busy(behind, version("1.0")))
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings(
            "order clear-record-5 try 1 of x is not started: busy with order o-1 try 1 of x",
            "order clear-record-6 try 1 of web is not run: web is not installed on this host",
        )))


# Proves a deferral of the version the service runs neither holds back a `clear_record` nor is ended by its verdict: with an
# uninstall of `x` deferred, a `clear_record` of `x` still runs at once; its verdict leaves the deferral's retry time on disk;
# and the uninstall sent again is still held back until it. Catches a `clear_record` held back by such a deferral, and its
# verdict taken as the end of that deferral.
def test_a_deferral_neither_holds_back_a_clear_record_nor_is_ended_by_its_verdict() raises:
    var sink = FakeSink.answering(_cleared())
    sink.add(SinkRule(Outcome.deferred(600)).because("drain_bound"))
    var rig = Rig.with_world(test_tmpdir(), "clear_record_deferral", World.with_orders(sink^))
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var first = uninstall("u-1", 1, "x")
    var clear = clear_record("clear-record-2", "x")
    rig.world.link.answer(reply_with(first, Feature.DEFERRED_V1))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())

    rig.world.link.answer(reply_with(clear, Feature.DEFERRED_V1))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    var ran = rig.world.orders.orders()
    assert_equal(len(ran), 2)
    assert_true(ran[0] == first)
    assert_true(ran[1] == clear)

    rig.world.link.answer(reply_with(uninstall("u-1", 2, "x"), Feature.DEFERRED_V1))
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    assert_equal(len(rig.world.orders.orders()), 2)
    var file = read_text(join(rig.service_dir("x"), DEFERRAL_FILE))
    assert_equal(
        file,
        '{"target":"1.0","reason":"drain_bound","retry_after_unix":' + String(START_UNIX + 600) + "}",
    )
    assert_equal("|".join(rig.world.log.lines()), "|".join(_strings("order u-1 try 2 of x is not run: deferred until unix second " + String(START_UNIX + 600))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
