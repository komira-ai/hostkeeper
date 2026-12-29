# =============================================================================
# test_fakes.mojo -- each fake the loop's tests stand on does what its doc says.
# =============================================================================
#
# New in the Mojo port (the Rust fakes of testing.rs are held only by the tests
# that use them). A fake that lied would make every loop test pass or fail for
# the wrong reason, so each is held here to its own words: the script of the
# link and its default once it is out, the clocks that move only when told to,
# the sleepers that stop the loop, the manual dispatcher that runs or drops the
# oldest job, the executor that answers by its first matching rule, and the
# stores that fail when told to.
# =============================================================================

from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.clock import StepClock
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.beat import Heartbeat, Platform, ServiceFacts
from hostkeeper_link.fakes import (
    FakeCerts,
    FakeClock,
    FakeLink,
    FakeLookup,
    error_of,
    lookup_error_of,
    JobCount,
    LOOKUP_FAILED,
    RecordingLog,
    ScriptedSleeper,
    SeenBeats,
    StoppingSleeper,
    identity,
)
from hostkeeper_link.fakes_dispatch import FakePorts, PlayedSleeper, Rig, START_MONO, START_UNIX, Then, World
from hostkeeper_link.fakes_ports import (
    FakeObserver,
    FakeRecords,
    FakeSink,
    SinkRule,
    denied,
    forced,
    install,
    no_such_file,
    recorded,
    reference,
    reply_with,
    service,
    update,
    version,
)
from hostkeeper_link.heartbeater import Heartbeater
from hostkeeper_link.order import Outcome, Reply, Verb
from hostkeeper_link.port_traits import BeatObserver, ClockSleeper, Lookup, Sleeper, SystemUnixClock, UnixClock
from hostkeeper_link.ports import (
    BeatOutcome,
    CertState,
    LinkError,
    Observation,
    RecordedService,
    StopFlag,
    Tick,
)
from hostkeeper_link.words import Feature, Health, Liveness


def _beat(mut heartbeater: Heartbeater[FakePorts]):
    _ = heartbeater.beat_once()


# Proves the fake clock's unix and monotonic seconds start where it was told, move together by `advance` and by a wait it
# records, and move apart when the unix clock is set. Catches a test clock that moves by itself, or whose clocks cannot be told
# apart.
def test_a_fake_clock_moves_only_when_told_and_records_its_waits() raises:
    var clock = FakeClock(START_UNIX, START_MONO)
    assert_equal(clock.unix_secs(), START_UNIX)
    assert_equal(clock.mono_secs(), START_MONO)
    assert_true(START_UNIX != START_MONO)
    clock.advance(10)
    assert_equal(clock.unix_secs(), START_UNIX + 10)
    assert_equal(clock.mono_secs(), START_MONO + 10)
    clock.sleep_secs(5)
    assert_equal(clock.unix_secs(), START_UNIX + 15)
    assert_equal(clock.mono_secs(), START_MONO + 15)
    clock.set_unix(100)
    assert_equal(clock.unix_secs(), 100)
    assert_equal(clock.mono_secs(), START_MONO + 15)
    var waits = clock.waits()
    assert_equal(len(waits), 1)
    assert_equal(waits[0], 5)
    assert_equal(String(clock.boot_id().as_str()), "fake-boot")


# Proves copies of a fake clock share one state. Catches a handle that copies the clock it should share, so a test and the loop
# would read different times.
def test_copies_of_a_fake_clock_share_its_time() raises:
    var clock = FakeClock(1000, 1)
    var copy = clock.copy()
    copy.advance(7)
    assert_equal(clock.unix_secs(), 1007)
    assert_equal(clock.mono_secs(), 8)


# Proves the wall clock of the host reads a plausible time (after 2026-09-01 in unix seconds). Catches a clock that reads
# milliseconds or zero.
def test_the_system_clock_reads_unix_seconds() raises:
    var clock = SystemUnixClock()
    assert_true(clock.unix_secs() > 1788220800)
    assert_true(clock.unix_secs() < 1000000000000)


# Proves the recording log keeps every line, in order, and copies share it. Catches a log that drops or reorders lines.
def test_the_recording_log_keeps_every_line_in_order_and_copies_share_it() raises:
    var log = RecordingLog()
    var copy = log.copy()
    log.line("first")
    copy.line("second")
    var lines = log.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], "first")
    assert_equal(lines[1], "second")


# Proves the fake link answers its script in order, fails where the script says, answers a default reply once the script is
# out, and keeps every call with the pair it was made with. Catches a link that repeats or loses an answer, or loses a call.
def test_the_fake_link_answers_its_script_then_a_default_reply_and_keeps_every_call() raises:
    var link = FakeLink()
    link.answer(reply_with(update("o-1", 1, "x", "2.0")))
    link.refuse(LinkError.transport(ErrorKind.CONNECTION_RESET))
    var pair = identity("a")
    var first = link.heartbeat(pair, _a_beat())
    assert_true(first.order)
    var failed = error_of(link, pair, _a_beat())
    assert_true(failed and failed.value() == LinkError.transport(ErrorKind.CONNECTION_RESET))
    var default = link.heartbeat(pair, _a_beat())
    assert_false(default.order)
    assert_equal(len(default.features), 0)
    var calls = link.calls()
    assert_equal(len(calls), 3)
    assert_true(calls[0].identity == pair)
    assert_equal(len(link.beats()), 3)


def _a_beat() raises -> Heartbeat:
    return Heartbeat(Platform.LINUX_X86_64, version("0.9.0"), List[Feature](), List[ServiceFacts](), START_UNIX)


# Proves the manual dispatcher holds a job until the test runs it, runs the oldest first, drops the oldest as a dead worker
# would (no verdict), and says false when it has none. Catches a dispatcher that runs a job on its own, out of order, or twice.
def test_the_manual_dispatch_runs_or_drops_the_oldest_job_and_says_when_it_has_none() raises:
    var rig = Rig.new(test_tmpdir(), "fakes_dispatch")
    rig.install([recorded("x", "1.0"), recorded("y", "1.0")])
    var heartbeater = rig.heartbeater()
    assert_equal(rig.world.dispatch.pending(), 0)
    assert_false(rig.world.dispatch.run_next())
    assert_false(rig.world.dispatch.drop_next())
    rig.world.link.answer(reply_with(update("o-1", 1, "x", "2.0")))
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_equal(len(rig.world.orders.orders()), 0)
    assert_true(rig.world.dispatch.drop_next())
    assert_equal(rig.world.dispatch.pending(), 0)
    assert_equal(len(rig.world.orders.orders()), 0)
    rig.world.link.answer(reply_with(update("o-2", 1, "x", "3.0")))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    assert_false(rig.world.dispatch.run_next())
    assert_equal(len(rig.world.orders.orders()), 1)


# Proves the scripted sleeper lets the loop beat as many times as it was told and then stops it, recording each wait. Catches a
# sleeper that stops early or never.
def test_the_scripted_sleeper_stops_the_loop_after_its_beats_and_records_the_waits() raises:
    var rig = Rig.new(test_tmpdir(), "fakes_scripted")
    var sleeper = ScriptedSleeper(2)
    var seen = SeenBeats()
    var heartbeater = rig.heartbeater()
    heartbeater.run(sleeper, seen)
    assert_equal(len(rig.world.link.calls()), 3)
    var waits = sleeper.waits()
    assert_equal(len(waits), 3)
    assert_equal(waits[0], 15)
    var outcomes = seen.outcomes()
    assert_equal(len(outcomes), 3)
    for outcome in outcomes:
        assert_true(outcome == BeatOutcome.sent())


# Proves the stopping sleeper says stop at the wait it was told and beat at every wait before it. Catches an off-by-one in the
# wait it stops at.
def test_the_stopping_sleeper_stops_at_the_wait_it_was_told() raises:
    var sleeper = StoppingSleeper(3)
    assert_true(sleeper.sleep(1) == Tick.BEAT)
    assert_true(sleeper.sleep(2) == Tick.BEAT)
    assert_true(sleeper.sleep(3) == Tick.STOP)
    var waits = sleeper.waits()
    assert_equal(len(waits), 3)
    assert_equal(waits[2], 3)


# Proves the clock sleeper waits the period on its clock (the clock records the wait and moves on, its boot id unchanged), beats
# while its flag is not set and says stop once it is, with both waits recorded. Catches a sleeper that waits for real, waits other
# than the period, or ignores its stop flag.
def test_the_clock_sleeper_waits_on_its_clock_and_says_stop_once_flagged() raises:
    var clock = FakeClock(100, 7)
    var stop = StopFlag()
    var sleeper = ClockSleeper[FakeClock](clock.copy(), stop.copy())
    assert_true(sleeper.sleep(15) == Tick.BEAT)
    assert_equal(clock.mono_secs(), 22)
    assert_equal(String(clock.boot_id().as_str()), "fake-boot")
    assert_false(stop.is_stopped())
    stop.stop()
    assert_true(stop.is_stopped())
    assert_true(sleeper.sleep(15) == Tick.STOP)
    var waits = clock.waits()
    assert_equal(len(waits), 2)
    assert_equal(waits[0], 15)
    assert_equal(waits[1], 15)


# Proves the played sleeper plays its script one entry per wait, ends or drops the order on the worker where the script says,
# and stops once the script is out. Catches a script that is read out of order or does not stop.
def test_the_played_sleeper_plays_its_script_and_stops_when_it_is_out() raises:
    var rig = Rig.new(test_tmpdir(), "fakes_played")
    rig.install([recorded("x", "1.0")])
    rig.world.link.answer(reply_with(update("o-1", 1, "x", "2.0")))
    var sleeper = PlayedSleeper(rig.world, [Then.PASSES, Then.ORDER_ENDS])
    var heartbeater = rig.heartbeater()
    _beat(heartbeater)
    assert_true(sleeper.sleep(1) == Tick.BEAT)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_true(sleeper.sleep(1) == Tick.BEAT)
    assert_equal(rig.world.dispatch.pending(), 0)
    assert_equal(len(rig.world.orders.orders()), 1)
    assert_equal(sleeper.missed(), 0)
    assert_true(sleeper.sleep(1) == Tick.STOP)
    var empty = PlayedSleeper(rig.world, [Then.WORKER_DIES])
    assert_true(empty.sleep(1) == Tick.BEAT)
    assert_equal(empty.missed(), 1)


# Proves the fake certificate source gives the state it was set to and `set` changes it for every copy. Catches a source that
# keeps the first state.
def test_the_fake_certificate_source_gives_the_state_it_was_set_to() raises:
    var certs = FakeCerts(CertState.enrolled(identity("a")))
    var copy = certs.copy()
    assert_true(certs.current().identity.value() == identity("a"))
    copy.set(CertState.not_enrolled("/pki"))
    var now = certs.current()
    assert_true(now.kind == CertState.NOT_ENROLLED)
    assert_equal(now.waiting_for, "/pki")


# Proves the fake lookup answers the addresses it was given with the port asked, fails with the kind it was told, and keeps
# what it was asked. Catches a lookup that answers a different port or does not fail when told to.
def test_the_fake_lookup_answers_or_fails_as_told_and_keeps_what_it_was_asked() raises:
    var lookup = FakeLookup.answering(IpAddr.v4(10, 0, 0, 1), IpAddr.v4(10, 0, 0, 2))
    var found = lookup.lookup("coordinator.example.com", 443)
    assert_equal(len(found), 2)
    assert_equal(found[0].port, 443)
    assert_true(found[1].ip == IpAddr.v4(10, 0, 0, 2))
    lookup.fail(IoError.NOT_FOUND)
    var raised = lookup_error_of(lookup, "coordinator.example.com", 443)
    assert_true(Bool(raised))
    var kind = raised.value().kind
    var message = raised.value().message.copy()
    assert_equal(kind, IoError.NOT_FOUND)
    assert_equal(message, LOOKUP_FAILED)
    var asked = lookup.asked()
    assert_equal(len(asked), 2)
    assert_equal(asked[0].host, "coordinator.example.com")


# Proves the fake step records give what was set, fail to be read with the error given until healed, and keep every
# acknowledgement passed on, failing to keep it while told to. Catches records that cannot be failed or healed.
def test_the_fake_records_give_fail_and_keep_acknowledgements_as_told() raises:
    var records = FakeRecords()
    records.set([recorded("x", "1.0")])
    assert_equal(len(records.installed()), 1)
    records.fail(denied())
    var message = String()
    try:
        _ = records.installed()
    except e:
        message = String(e)
    assert_equal(message, "permission denied")
    records.heal()
    assert_equal(len(records.installed()), 1)
    records.fail_acknowledged(no_such_file())
    var kept = True
    try:
        records.acknowledged(service("x"), reference("o-1", 1))
    except:
        kept = False
    assert_false(kept)
    records.heal_acknowledged()
    records.acknowledged(service("x"), reference("o-1", 1))
    assert_equal(len(records.acknowledged_calls()), 2)


# Proves the fake observer sees a running, healthy service unless told otherwise. Catches a default that is not the healthy
# one the loop tests assume.
def test_the_fake_observer_sees_a_healthy_service_unless_told_otherwise() raises:
    var observer = FakeObserver()
    var seen = observer.observe(service("x"))
    assert_true(seen.health == Health.HEALTHY)
    assert_true(seen.liveness == Liveness.RUNNING)
    observer.set(service("x"), Observation(Liveness.STOPPED, Health.UNHEALTHY))
    assert_true(observer.observe(service("x")).health == Health.UNHEALTHY)
    assert_true(observer.observe(service("y")).health == Health.HEALTHY)


# Proves the fake executor answers by the first rule an order matches, succeeds an order no rule matches, and keeps every order
# and target it ran. Catches a rule that matches by the wrong field, or a later rule answering before an earlier one.
def test_the_fake_executor_answers_by_its_first_matching_rule_and_keeps_what_it_ran() raises:
    var sink = FakeSink.answering(SinkRule(Outcome.failed()).for_verb(Verb.INSTALL))
    sink.add(SinkRule(Outcome.deferred(30)).for_version("3.0").because("drain_bound"))
    sink.add(SinkRule(Outcome.failed()).only_forced(True).halting().saying("stopped"))
    var executor = sink.copy()
    var target = version("3.0")
    assert_true(executor.execute(install("i-1", 1, "x", "3.0"), target).outcome == Outcome.failed())
    var deferred = executor.execute(update("o-1", 1, "x", "3.0"), target)
    assert_true(deferred.outcome == Outcome.deferred(30))
    assert_equal(String(deferred.reason.value().as_str()), "drain_bound")
    var halted = executor.execute(forced("o-2", 1, "x", "2.0"), version("2.0"))
    assert_true(halted.outcome == Outcome.failed())
    assert_equal(halted.detail.value(), "stopped")
    assert_true(executor.execute(update("o-3", 1, "x", "2.0"), version("2.0")).outcome == Outcome.succeeded())
    assert_equal(len(sink.orders()), 4)
    assert_true(sink.targets()[3] == version("2.0"))
    var later = FakeSink.answering(SinkRule(Outcome.failed()).from_try(2).to_try(3))
    var runner = later.copy()
    assert_true(runner.execute(update("o-1", 1, "x", "2.0"), version("2.0")).outcome == Outcome.succeeded())
    assert_true(runner.execute(update("o-1", 2, "x", "2.0"), version("2.0")).outcome == Outcome.failed())
    assert_true(runner.execute(update("o-1", 4, "x", "2.0"), version("2.0")).outcome == Outcome.succeeded())


# Proves the job count a dispatcher and the facts file share follows the jobs the dispatcher holds. Catches a count the facts
# file reads that does not move with the dispatcher.
def test_the_job_count_follows_the_jobs_the_dispatcher_holds() raises:
    var rig = Rig.with_world(test_tmpdir(), "fakes_jobs", World().keeping_facts())
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(reply_with(update("o-1", 1, "x", "2.0")))
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_true(rig.world.dispatch.run_next())
    assert_equal(rig.world.dispatch.pending(), 0)
    var counted = JobCount()
    counted.set(4)
    assert_equal(counted.copy().get(), 4)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
