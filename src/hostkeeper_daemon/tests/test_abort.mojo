# =============================================================================
# test_abort.mojo -- `abort` through `Daemon.abort` and the coordinator's order: a running step stopped by name and its update
# ended `Halt`, a step that could not be stopped ended and its service let go, and a service with nothing running refused and
# untouched. All on fakes: a launcher that holds a step until it is stopped or released, a clock that moves when told, and an
# alert sink.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/abort.rs, all 15 of its tests:
# abort_stops_an_unbounded_prepare_and_halts_the_order,
# abort_between_two_steps_ends_the_order_before_the_next_step_launches,
# abort_while_the_runner_waits_between_two_steps_stops_nothing_and_launches_nothing_more,
# a_wait_for_a_runner_whose_order_never_reaches_the_lock_fails_naming_the_order,
# a_wait_for_an_abort_that_never_waits_for_the_order_fails_naming_the_abort,
# abort_that_cannot_stop_the_unit_marks_unstoppable, abort_retries_a_stop_that_fails_then_works,
# abort_of_an_unstopped_service_whose_unit_has_since_exited_halts_aborted_by_operator,
# abort_with_no_step_running_is_refused_and_writes_nothing,
# abort_by_coordinator_order_and_by_daemon_abort_end_in_the_same_state,
# abort_takes_no_step_lock_and_touches_only_its_service, a_resent_abort_order_is_answered_from_the_first_answer,
# abort_of_a_running_step_that_cannot_be_stopped_closes_it_unstoppable_and_the_order_keeps_the_lock,
# abort_refuses_a_held_lock_its_record_does_not_name and
# an_unstopped_abort_whose_params_file_cannot_be_removed_still_lets_the_lock_go. None is left out.
#
# Every wait here ends: each names the party that would send what it waits for (the thread of an order or an abort, the
# dead-man's ticks on the clock), and fails the test, naming what ended, when that party is over first. An abort is run on a
# thread of its own and checked once it waits for the order, so an abort that stops nothing, or a wrong unit, fails rather than
# waits for an order whose step is held until it is stopped. No test asserts a time: the clock is a `TestClock` that moves when
# told.
#
# The two Rust `#[should_panic]` tests are tests that run the scenario inside `try` and compare the start of the error's text;
# the Rust `spawn(name, ...)` name of a thread is the `describe` text of the harness's `Spawned`, so it is not passed here.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import Version

from hostkeeper_daemon.alerts import ALERT_UNSTOPPABLE, alert_line
from hostkeeper_daemon.locks import Package
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Refused, Reply
from hostkeeper_daemon.testing_assert import alerting, halt_state, halted, lines, name, snapshot, succeeded
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_host import StdHost, TestDaemon, pv
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import abort_order, abort_order_id, d, update_order
from hostkeeper_daemon.testing_signal import lock_waits
from hostkeeper_daemon.testing_threads import spawn_abort, spawn_order
from hostkeeper_daemon.verbs_abort import ABORT_STOP_ATTEMPTS
from hostkeeper_hook import Step, Verdict, VerdictKind
from hostkeeper_steps._sys import join, lstat, mkdir_p, unlink
from hostkeeper_steps.order import REASON_ABORTED, REASON_UNSTOPPABLE
from hostkeeper_steps.record import PARAMS_FILE, RECORD_FILE, Record, State


def _exists(path: String) raises -> Bool:
    """A file, a link or a directory is at `path`."""
    if lstat(path):
        return True
    return False


def _assert_strings(got: List[String], want: List[String], what: String) raises:
    """`got` is exactly `want`, in order."""
    assert_equal(len(got), len(want), what + ": the count")
    for i in range(len(got)):
        assert_equal(got[i], want[i], what + ": entry " + String(i))


def _assert_steps(got: List[Step], want: List[Step], what: String) raises:
    """The steps `got` are exactly `want`, in order."""
    assert_equal(len(got), len(want), what + ": the count")
    for i in range(len(got)):
        assert_true(got[i] == want[i], what + ": step " + String(i))


def _unbounded(rig: StdHost, service: String, version: String) raises:
    """`service` at `version` with an unbounded `prepare` (`prepare = 0`), installed over the base."""
    var text = manifest_text(service, version).replace("prepare = 600", "prepare = 0")
    rig.manifest(service, version, text)
    rig.add(service, version)


def _record(rig: StdHost, service: String) raises -> Record:
    """The record of `service`, which must be there."""
    return rig.record(service)


def _refused_of(daemon: TestDaemon, service: String) raises -> Refused:
    """The refusal of the abort of `service`; an abort that is not refused is an error of the test."""
    try:
        _ = daemon.abort(name(service))
    except e:
        return e.copy()
    raise Error("the abort of " + service + " was not refused")


def _unstopped(rig: StdHost) raises -> TestDaemon:
    """A daemon whose dead-man watches the steps on a clock that moves only when told: an update of `alpha` 2.0.0 whose `prepare`
    ran past its bound and could not be stopped, so its runner stopped `Unstopped` and its service is locked for good. Every stop
    of `alpha` fails until the test allows it."""
    rig.add("alpha", "2.0.0")
    rig.add("alpha", "3.0.0")
    rig.add("beta", "2.0.0")
    rig.launcher.fail_stops("alpha")
    var stops = rig.launcher.stops_seen()
    var gate = rig.launcher.hold("alpha", Step.PREPARE)
    var clock = TestClock.frozen()
    var ports = rig.ports()
    ports.clock = clock.copy()
    ports.poll_secs = Optional[UInt64](1)
    var daemon = rig.daemon_with_ports(ports^)
    var first = spawn_order(daemon, rig.update("alpha", "2.0.0", 1))
    gate.entered(first)
    clock.advance(601)
    # The dead-man ticks, then sleeps on the clock: by its second sleep from here, one whole tick has looked past the bound.
    var ticked = clock.sleeps(2)
    assert_equal(stops.wait(ticked), "updater-alpha-prepare-1", "the dead-man's stop")
    gate.release()
    var reply = first.result()
    assert_true(reply.refusal() == Optional[Refusal](Refusal.UNSTOPPED), String(reply))
    return daemon^


# Proves an unbounded `prepare` held until its unit is stopped is aborted by `Daemon.abort` from another thread: the one stop
# names the record's unit, the order's own reply is `Halt` `aborted_by_operator`, the record says so, no step ran after
# `prepare`, the params file is gone, a later order of the service is `halted` (not `busy`), and another service's order that
# waited for the step lock meanwhile ran to its end. Catches an abort that waits for a bound, stops a wrong unit, runs a
# rollback, leaves the lock held or the record `running`.
def test_abort_stops_an_unbounded_prepare_and_halts_the_order() raises:
    var rig = StdHost.new("abort-unbounded")
    _unbounded(rig, "web", "2.0.0")
    rig.add("web", "2.1.0")
    rig.add("beta", "2.0.0")
    var gate = rig.launcher.hold_until_stopped("web", Step.PREPARE)
    var daemon = rig.daemon()
    var order = spawn_order(daemon, rig.update("web", "2.0.0", 1))
    gate.entered(order)
    var asked = rig.asked()
    var other = spawn_order(daemon, rig.update("beta", "2.0.0", 1))
    assert_equal(asked.wait(other), "beta=" + pv("2.0.0"), "beta has its package")
    var unit = _record(rig, "web").unit(Step.PREPARE)

    var waits = lock_waits(daemon.ctx.locks)
    var abort = spawn_abort(daemon, name("web"))
    # The abort stops the step's unit, then waits for the order to let go of the lock.
    assert_equal(waits.wait(abort), "web", "the abort waits for the order")
    var one = List[String]()
    one.append(unit)
    _assert_strings(rig.launcher.stops(), one, "the stops")
    var aborted = abort.result().aborted()

    assert_equal(order.result(), halted(REASON_ABORTED))
    assert_true(aborted.record.state == halt_state(REASON_ABORTED), "the aborted record's state")
    assert_true(aborted.record.step == Step.PREPARE, "the aborted record's step")
    assert_equal(aborted.unit, Optional[String](unit))
    var rec = _record(rig, "web")
    assert_true(rec.state == halt_state(REASON_ABORTED), "the record's state")
    var only_prepare = List[Step]()
    only_prepare.append(Step.PREPARE)
    _assert_steps(rig.launcher.steps("web"), only_prepare, "the steps of web")
    assert_false(_exists(join(join(rig.state, "web"), PARAMS_FILE)), "the params file is gone")
    assert_false(Bool(daemon.ctx.locks.holder(name("web"))), "the lock is let go")
    var later = daemon.order(rig.update("web", "2.1.0", 2))
    assert_true(later.refusal() == Optional[Refusal](Refusal.HALTED), String(later))
    assert_equal(other.result(), succeeded())
    assert_true(rig.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


# Proves an abort that comes while `prepare` is running stops its unit, the step then returns, and `cutover` is never launched;
# the update ends `Halt` `aborted_by_operator`. Catches an abort read only after the next step is launched.
def test_abort_between_two_steps_ends_the_order_before_the_next_step_launches() raises:
    var rig = StdHost.new("abort-between")
    rig.add("web", "2.0.0")
    var gate = rig.launcher.hold("web", Step.PREPARE)
    var daemon = rig.daemon()
    var order = spawn_order(daemon, rig.update("web", "2.0.0", 1))
    gate.entered(order)
    var waits = lock_waits(daemon.ctx.locks)
    var abort = spawn_abort(daemon, name("web"))
    # The abort has asked the runner to end the update, stopped the unit, and waits for the order; the step then returns.
    assert_equal(waits.wait(abort), "web", "the abort waits for the order")
    var units = List[String]()
    units.append("updater-web-prepare-1")
    _assert_strings(rig.launcher.stops(), units, "the stops")
    gate.release()
    var aborted = abort.result().aborted()
    assert_equal(order.result(), halted(REASON_ABORTED))
    var only_prepare = List[Step]()
    only_prepare.append(Step.PREPARE)
    _assert_steps(rig.launcher.steps("web"), only_prepare, "the steps of web")
    assert_equal(aborted.unit, Optional[String]("updater-web-prepare-1"))
    assert_true(aborted.record.state == halt_state(REASON_ABORTED), "the aborted record's state")


struct Missing(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a variant of `_abort_while_waiting` leaves out, so that a signal its waits name never comes: each variant fails,
    naming what ended, where the scenario would otherwise wait for good."""

    comptime NOTHING = Missing(0)
    """The scenario as it is: every signal comes."""
    comptime ORDER_REACHES_THE_LOCK = Missing(1)
    """The order is refused before it takes the service's lock (its digest is not one), so its runner never waits between two
    tries."""
    comptime ABORT_WAITS_FOR_THE_ORDER = Missing(2)
    """The abort names a service that runs nothing, so it never waits for the order."""
    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


def _abort_while_waiting(rig_name: String, missing: Missing) raises:
    """The scenario of `test_abort_while_the_runner_waits_between_two_steps_stops_nothing_and_launches_nothing_more`, with
    `missing` left out."""
    var rig = StdHost.new(rig_name)
    rig.add("web", "2.0.0")
    rig.launcher.exits("web", Step.VERIFY, 75)
    var sleep = rig.clock.park_next_sleep()
    var daemon = rig.daemon()
    var ordered = rig.update("web", "2.0.0", 1)
    if missing == Missing.ORDER_REACHES_THE_LOCK:
        ordered = update_order("web", "2.0.0", "not-a-digest", 1)
    var order = spawn_order(daemon, ordered^)
    try:
        sleep.entered(order)
    except missed:
        raise Error("the runner waits between two tries: " + String(missed))
    var waits = lock_waits(daemon.ctx.locks)
    var target = String("web")
    if missing == Missing.ABORT_WAITS_FOR_THE_ORDER:
        target = "beta"
    var abort = spawn_abort(daemon, name(target))
    # The abort has asked the runner to end the update and waits for the order; then the runner's wait ends. The record says the
    # deferred `verify` is done, no step is running.
    var heard = String()
    try:
        heard = waits.wait(abort)
    except missed:
        raise Error("the abort waits for the order: " + String(missed))
    assert_equal(heard, "web", "the abort waits for the order")
    assert_true(_record(rig, "web").state.kind == State.DONE, "the deferred verify is done")
    sleep.release()
    var aborted = abort.result().aborted()
    assert_equal(order.result(), halted(REASON_ABORTED))
    assert_equal(aborted.unit, Optional[String]())
    assert_equal(len(rig.launcher.stops()), 0, "nothing is stopped")
    var steps = List[Step]()
    steps.append(Step.PREPARE)
    steps.append(Step.CUTOVER)
    steps.append(Step.VERIFY)
    _assert_steps(rig.launcher.steps("web"), steps, "the steps of web")


# Proves that while the runner waits between two tries of `verify` (it deferred), nothing is stopped, and the update ends `Halt`
# before `verify` is launched again. Catches an abort that waits for a step it cannot see, or stops a unit that is not running.
def test_abort_while_the_runner_waits_between_two_steps_stops_nothing_and_launches_nothing_more() raises:
    _abort_while_waiting("abort-waiting", Missing.NOTHING)


def _error_text_of_waiting(rig_name: String, missing: Missing) raises -> String:
    """The text of the error `_abort_while_waiting` ends in; a scenario that ends well is an error of the test."""
    try:
        _abort_while_waiting(rig_name, missing)
    except e:
        return String(e)
    raise Error("the scenario ended without an error")


# Proves the order is refused before it takes the service's lock, and the wait for its runner's sleep fails, naming the order's
# refusal (the Rust `should_panic` test: the error text starts with the expected text). Catches a wait for the runner that does
# not end when the order never reaches the lock: it waited for good before.
def test_a_wait_for_a_runner_whose_order_never_reaches_the_lock_fails_naming_the_order() raises:
    var text = _error_text_of_waiting("abort-no-lock", Missing.ORDER_REACHES_THE_LOCK)
    var expected = String(
        'the runner waits between two tries: Missed { over: "the order returned Refused { refusal: InvalidOrder'
    )
    assert_true(text.startswith(expected), text)


# Proves an abort of a service that runs nothing is refused, and the wait for it fails, naming the abort's refusal (the Rust
# `should_panic` test: the error text starts with the expected text). Catches a wait for the abort that does not end when the
# abort never waits for the order (the spin on a count of waiters, before).
def test_a_wait_for_an_abort_that_never_waits_for_the_order_fails_naming_the_abort() raises:
    var text = _error_text_of_waiting("abort-no-wait", Missing.ABORT_WAITS_FOR_THE_ORDER)
    var expected = String(
        'the abort waits for the order: Missed { over: "the abort returned Err(Refused { refusal: NothingRunning'
    )
    assert_true(text.startswith(expected), text)


# Proves that before the abort the service is locked for good (another order is `busy`, `Status` shows it stuck, another service
# still runs); the abort tries the stop `ABORT_STOP_ATTEMPTS` times, closes the record `unstoppable`, raises one alert naming
# the service, the unit and the launcher's error, and lets go of the lock, so the next order is `halted`. Catches a retry count
# that is not the constant, an alert missing or doubled, a record that says `aborted_by_operator` for a unit still running, or a
# lock kept.
def test_abort_that_cannot_stop_the_unit_marks_unstoppable() raises:
    var rig = StdHost.new("abort-unstoppable")
    var first = _unstopped(rig)
    var alpha = name("alpha")
    var other = first.order(rig.update("alpha", "3.0.0", 2))
    assert_true(other.refusal() == Optional[Refusal](Refusal.BUSY), String(other))
    var status = first.status()
    assert_true(status.services[0].stuck, "status shows alpha stuck")
    assert_equal(first.order(rig.update("beta", "2.0.0", 1)), succeeded())
    var pair = alerting(first^)
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var before = len(rig.launcher.stops())

    var aborted = daemon.abort(alpha)

    var unit = String("updater-alpha-prepare-1")
    var stops = rig.launcher.stops()
    assert_equal(len(stops) - before, ABORT_STOP_ATTEMPTS, "the stops the abort tried")
    for i in range(before, len(stops)):
        assert_equal(stops[i], unit, "every stop names the unit")
    assert_equal(aborted.unit, Optional[String](unit))
    assert_true(aborted.record.state == halt_state(REASON_UNSTOPPABLE), "the aborted record's state")
    assert_true(_record(rig, "alpha").state == halt_state(REASON_UNSTOPPABLE), "the record's state")
    var detail = String(
        "service=alpha unit=",
        unit,
        ": an abort could not stop it: ",
        "the launcher failed: ",
        unit,
        " could not be stopped",
    )
    var alerts = List[String]()
    alerts.append(alert_line(ALERT_UNSTOPPABLE, detail))
    _assert_strings(lines(log), alerts, "the alerts")
    assert_false(Bool(daemon.ctx.locks.holder(alpha)), "the lock is let go")
    assert_false(_exists(join(join(rig.state, "alpha"), PARAMS_FILE)), "the params file is gone")
    var next = daemon.order(rig.update("alpha", "3.0.0", 3))
    assert_true(next.refusal() == Optional[Refusal](Refusal.HALTED), String(next))
    assert_true(rig.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


# Proves two stops fail and the third works: the record is `aborted_by_operator` after three calls, and nothing is alerted.
# Catches a first failed stop taken as final.
def test_abort_retries_a_stop_that_fails_then_works() raises:
    var rig = StdHost.new("abort-retry")
    var first = _unstopped(rig)
    rig.launcher.allow_stops("alpha")
    rig.launcher.fail_stops_times("alpha", 2)
    var pair = alerting(first^)
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var before = len(rig.launcher.stops())
    var aborted = daemon.abort(name("alpha"))
    assert_equal(len(rig.launcher.stops()) - before, 3, "three stops")
    assert_true(aborted.record.state == halt_state(REASON_ABORTED), "the aborted record's state")
    assert_equal(len(lines(log)), 0, "nothing is alerted")


# Proves the unit of a step that could not be stopped at its bound has since exited, the abort's one stop works, the record is
# `aborted_by_operator`, and the service's lock is let go. Catches the unstopped case handled only when the stop fails.
def test_abort_of_an_unstopped_service_whose_unit_has_since_exited_halts_aborted_by_operator() raises:
    var rig = StdHost.new("abort-exited")
    var daemon = _unstopped(rig)
    rig.launcher.allow_stops("alpha")
    var before = len(rig.launcher.stops())
    var aborted = daemon.abort(name("alpha"))
    var stops = rig.launcher.stops()
    assert_equal(len(stops) - before, 1, "one stop")
    assert_equal(stops[before], "updater-alpha-prepare-1")
    assert_true(_record(rig, "alpha").state == halt_state(REASON_ABORTED), "the record's state")
    assert_true(aborted.record.state == halt_state(REASON_ABORTED), "the aborted record's state")
    assert_false(Bool(daemon.ctx.locks.holder(name("alpha"))), "the lock is let go")


# Proves a service with no record, one whose update ended, and one whose update was deferred are each refused `nothing_running`,
# as an order and as a call, and every file of the state directory is as it was. Catches an abort that invents a halt for an
# idle service.
def test_abort_with_no_step_running_is_refused_and_writes_nothing() raises:
    var rig = StdHost.new("abort-idle")
    rig.add("fresh", "2.0.0")
    rig.add("done", "2.0.0")
    rig.add("later", "2.0.0")
    rig.launcher.exits("later", Step.PREPARE, 75)
    var daemon = rig.daemon()
    assert_equal(daemon.order(rig.update("done", "2.0.0", 1)), succeeded())
    var deferred = daemon.order(rig.update("later", "2.0.0", 1))
    assert_true(
        deferred.kind == Reply.FINISHED and deferred.verdict.kind == VerdictKind.DEFERRED, String(deferred)
    )
    mkdir_p(rig.state)
    var before = snapshot(rig.state)
    var services = List[String]()
    services.append("fresh")
    services.append("done")
    services.append("later")
    for service in services:
        var refused = _refused_of(daemon, service)
        var detail = "no step of " + service + " is running"
        assert_equal(refused, Refused(Refusal.NOTHING_RUNNING, detail), service)
        var reply = daemon.order(abort_order(service, 1))
        assert_true(reply.refusal() == Optional[Refusal](Refusal.NOTHING_RUNNING), service)
    _assert_strings(snapshot(rig.state), before, "the state directory")
    assert_equal(len(rig.launcher.stops()), 0, "nothing is stopped")


struct _Ended(Copyable, Movable):
    """How an aborted update ended: its record's state, step, attempt and generation, and the stops the launcher saw."""

    var state: State
    var step: Step
    var attempt: UInt32
    var generation: UInt64
    var stops: List[String]

    def __init__(out self, rec: Record, var stops: List[String]):
        self.state = rec.state.copy()
        self.step = rec.step
        self.attempt = rec.attempt
        self.generation = rec.generation
        self.stops = stops^


# Proves the scenario of the first test, aborted once by the coordinator's order and once by `Daemon.abort` in the process, ends
# in the same record (state, step, attempt, generation), with the same stop. Catches the two entry points diverging.
def test_abort_by_coordinator_order_and_by_daemon_abort_end_in_the_same_state() raises:
    var ended = List[_Ended]()
    for round in range(2):
        var by_order = round == 0
        var rig_name = String("abort-by-call")
        if by_order:
            rig_name = "abort-by-order"
        var rig = StdHost.new(rig_name)
        _unbounded(rig, "web", "2.0.0")
        var gate = rig.launcher.hold_until_stopped("web", Step.PREPARE)
        var daemon = rig.daemon()
        var order = spawn_order(daemon, rig.update("web", "2.0.0", 1))
        gate.entered(order)
        var waits = lock_waits(daemon.ctx.locks)
        var units = List[String]()
        units.append("updater-web-prepare-1")
        # Either way the abort stops the unit, then waits for the order to let go of the lock.
        if by_order:
            var abort = spawn_order(daemon, abort_order("web", 1))
            assert_equal(waits.wait(abort), "web", "the abort waits for the order")
            _assert_strings(rig.launcher.stops(), units, "the stops")
            assert_equal(abort.result(), halted(REASON_ABORTED))
        else:
            var abort = spawn_abort(daemon, name("web"))
            assert_equal(waits.wait(abort), "web", "the abort waits for the order")
            _assert_strings(rig.launcher.stops(), units, "the stops")
            _ = abort.result().aborted()
        assert_equal(order.result(), halted(REASON_ABORTED))
        ended.append(_Ended(_record(rig, "web"), rig.launcher.stops()))
    assert_true(ended[0].state == ended[1].state, "the record's state")
    assert_true(ended[0].step == ended[1].step, "the record's step")
    assert_equal(ended[0].attempt, ended[1].attempt, "the record's attempt")
    assert_equal(ended[0].generation, ended[1].generation, "the record's generation")
    _assert_strings(ended[0].stops, ended[1].stops, "the stops")


# Proves that while `alpha` runs a step (holding the step lock) and `beta`'s order waits for it, an abort of `beta` is refused at
# once (no step of it runs); the abort of `alpha` stops only `alpha`'s unit, and `beta` then runs its step, its record and unit
# untouched by the abort. Catches an abort that is global or waits on the step lock.
def test_abort_takes_no_step_lock_and_touches_only_its_service() raises:
    var rig = StdHost.new("abort-only")
    _unbounded(rig, "alpha", "2.0.0")
    rig.add("beta", "2.0.0")
    var alpha_gate = rig.launcher.hold_until_stopped("alpha", Step.PREPARE)
    var beta_gate = rig.launcher.hold("beta", Step.PREPARE)
    var daemon = rig.daemon()
    var alpha = spawn_order(daemon, rig.update("alpha", "2.0.0", 1))
    alpha_gate.entered(alpha)
    var asked = rig.asked()
    var beta = spawn_order(daemon, rig.update("beta", "2.0.0", 1))
    assert_equal(asked.wait(beta), "beta=" + pv("2.0.0"), "beta has its package")
    var refused = _refused_of(daemon, "beta")
    assert_true(refused.refusal == Refusal.NOTHING_RUNNING, "beta runs no step")

    var waits = lock_waits(daemon.ctx.locks)
    var abort = spawn_abort(daemon, name("alpha"))
    assert_equal(waits.wait(abort), "alpha", "the abort waits for alpha's order")
    var units = List[String]()
    units.append("updater-alpha-prepare-1")
    _assert_strings(rig.launcher.stops(), units, "the stops")
    _ = abort.result().aborted()
    assert_equal(alpha.result(), halted(REASON_ABORTED))
    beta_gate.entered(beta)
    assert_true(_record(rig, "beta").state.kind == State.RUNNING, "beta's record is running")
    _assert_strings(rig.launcher.stops(), units, "the stops after beta runs")
    beta_gate.release()
    assert_equal(beta.result(), succeeded())
    assert_true(rig.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


# Proves the same try of an abort order sent twice is answered from the first answer (marked resent) and stops nothing more;
# another try, and another abort order with the same try, are new aborts, which find nothing running. Catches try rules that do
# not cover `abort`, or that take another order for a resend.
def test_a_resent_abort_order_is_answered_from_the_first_answer() raises:
    var rig = StdHost.new("abort-resend")
    rig.add("web", "2.0.0")
    var gate = rig.launcher.hold_until_stopped("web", Step.PREPARE)
    var daemon = rig.daemon()
    var order = spawn_order(daemon, rig.update("web", "2.0.0", 1))
    gate.entered(order)
    var waits = lock_waits(daemon.ctx.locks)
    var abort = spawn_order(daemon, abort_order("web", 4))
    assert_equal(waits.wait(abort), "web", "the abort waits for the order")
    var units = List[String]()
    units.append("updater-web-prepare-1")
    _assert_strings(rig.launcher.stops(), units, "the stops")
    assert_equal(abort.result(), halted(REASON_ABORTED))
    assert_equal(order.result(), halted(REASON_ABORTED))
    var resent = Reply.finished(Verdict.halt(), Optional[String](REASON_ABORTED), True)
    assert_equal(daemon.order(abort_order("web", 4)), resent)
    assert_equal(len(rig.launcher.stops()), 1, "the resend stops nothing more")
    var again = daemon.order(abort_order("web", 5))
    assert_true(again.refusal() == Optional[Refusal](Refusal.NOTHING_RUNNING), String(again))
    assert_equal(daemon.order(abort_order("web", 5)), again)
    var other = daemon.order(abort_order_id("abort-web-later", "web", 4))
    assert_true(other.refusal() == Optional[Refusal](Refusal.NOTHING_RUNNING), String(other))
    assert_equal(len(rig.launcher.stops()), 1, "no other abort stops anything")


# Proves every stop of a running step fails, so the abort closes the record `unstoppable` at once with one alert, and the order
# keeps the service's lock until its step ends; the order's own reply is then `Halt` `unstoppable`, and the lock is let go.
# Catches an abort that writes `aborted_by_operator` for a unit still running, waits for it, or lets go of the order's lock.
def test_abort_of_a_running_step_that_cannot_be_stopped_closes_it_unstoppable_and_the_order_keeps_the_lock() raises:
    var rig = StdHost.new("abort-running-unstoppable")
    rig.add("web", "2.0.0")
    rig.add("web", "2.1.0")
    rig.launcher.fail_stops("web")
    var gate = rig.launcher.hold("web", Step.PREPARE)
    var pair = alerting(rig.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var order = spawn_order(daemon, rig.update("web", "2.0.0", 1))
    gate.entered(order)
    # Every stop fails: the abort closes the record and returns without waiting for the order.
    var aborted = daemon.abort(name("web"))
    assert_true(aborted.record.state == halt_state(REASON_UNSTOPPABLE), "the aborted record's state")
    assert_equal(len(lines(log)), 1, "one alert")
    var held = daemon.ctx.locks.holder(name("web"))
    assert_true(Bool(held), "the order keeps the lock")
    assert_false(held.value().stuck, "the lock is not stuck")
    gate.release()
    assert_equal(order.result(), halted(REASON_UNSTOPPABLE))
    assert_true(_record(rig, "web").state == halt_state(REASON_UNSTOPPABLE), "the record's state")
    assert_false(Bool(daemon.ctx.locks.holder(name("web"))), "the lock is let go")
    var next = daemon.order(rig.update("web", "2.1.0", 2))
    assert_true(next.refusal() == Optional[Refusal](Refusal.HALTED), String(next))
    assert_true(rig.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")
    assert_equal(len(lines(log)), 1, "still one alert")


# Proves a lock held for good while the record says the update ended (a step of the boot work holds it) is `nothing_running` and
# stays held; an unstopped service whose record is gone is `store_failed`, and its lock stays held too. Catches an abort that lets
# go of a lock its record does not explain, or reports success with no record.
def test_abort_refuses_a_held_lock_its_record_does_not_name() raises:
    var rig = StdHost.new("abort-not-named")
    rig.add("web", "2.0.0")
    var daemon = rig.daemon()
    assert_equal(daemon.order(rig.update("web", "2.0.0", 1)), succeeded())
    var package = Package(HookedVerb.UPDATE, Version.parse("2.0.0"), PackageDigest.new(d()).value())
    var web = name("web")
    daemon.ctx.locks.take(web, package).keep()
    var refused = _refused_of(daemon, "web")
    assert_true(refused.refusal == Refusal.NOTHING_RUNNING, "the record names no step")
    assert_true(daemon.ctx.locks.holder(web).value().stuck, "the lock stays held")

    var rig_gone = StdHost.new("abort-record-gone")
    var unstopped = _unstopped(rig_gone)
    unlink(join(join(rig_gone.state, "alpha"), RECORD_FILE))
    var gone = _refused_of(unstopped, "alpha")
    var text = "the step record of the aborted update is gone"
    assert_equal(gone, Refused(Refusal.STORE_FAILED, text))
    assert_true(unstopped.ctx.locks.holder(name("alpha")).value().stuck, "alpha's lock stays held")
    assert_true(rig.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")
    assert_true(rig_gone.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


# Proves the abort of an unstopped update whose params file cannot be removed closes the record and lets the lock go, then
# answers `store_failed` for the file. Catches a lock kept for good when the params file cannot be removed.
def test_an_unstopped_abort_whose_params_file_cannot_be_removed_still_lets_the_lock_go() raises:
    var rig = StdHost.new("abort-params-stuck")
    var daemon = _unstopped(rig)
    rig.launcher.allow_stops("alpha")
    var params = join(join(rig.state, "alpha"), PARAMS_FILE)
    unlink(params)
    mkdir_p(join(params, "in-the-way"))
    var refused = _refused_of(daemon, "alpha")
    assert_true(refused.refusal == Refusal.STORE_FAILED, "the params file stays")
    assert_true(_record(rig, "alpha").state == halt_state(REASON_ABORTED), "the record's state")
    assert_false(Bool(daemon.ctx.locks.holder(name("alpha"))), "the lock is let go")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
