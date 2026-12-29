# =============================================================================
# test_retries.mojo -- the fleet's side of `Hosts.Retry`: the failed reports set aside, the orders the coordinator named.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/fleet_retry_tests.rs, all six tests, to `FleetState`: a report set aside is taken
# out of each beat until the host reports again, only a failure of a version the host does not run is set aside, the current
# order shows its id, try and target, a forgotten host leaves nothing set aside, an ack stands while its report is set aside,
# and a report that names no try ends once a second order was given. With them new tests of the parts of fleet_retry.rs and
# fleet_autoretry.rs that no Rust test reaches without a coordinator's rig: `set_aside_all`, the automatic retry of a failure
# the host can clear by itself (`retry_by_itself`, `failing`, `failures_in_a_row`, `declined_in_a_row`).
#
# Not ported: group_retry_tests.rs (`Hosts.Retry` and `Hosts.ClearRecord` of a package only a host group lists) and
# retry_tests.rs (`Hosts.Retry` from the outside), which drive the coordinator's calls through its rig and audit log; the
# call itself (`retry`) is test_retry.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import (
    DeferredReport,
    Health,
    HostId,
    Heartbeat,
    Outcome,
    Phase,
    Platform,
    ServiceBeat,
    Token,
    UpdateResult,
    Version,
)

from hostkeeper_coordinator_store.halts import FailureAck
from hostkeeper_coordinator_store.ops_state import ServiceOps

from hostkeeper_decide.consts import ORDER_AGE
from hostkeeper_decide.settings import DeferBackoff
from hostkeeper_decide.testing import id, role, version

from hostkeeper_coordinator_fleet.acks import stale_acks
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.testing import WEB, failed, runs, web_beat


def _heard(beat: Heartbeat) raises -> FleetState:
    """A fleet that heard `beat` of `web` from `d1` at one second."""
    var state = FleetState(0, 0)
    state.record_in(String(WEB), id("d1"), role("daemon"), beat.copy(), 1)
    return state^


def _kept(state: FleetState, host: HostId) -> Optional[UpdateResult]:
    """The report the fleet keeps of `web` from `host`."""
    var held = state.fleet.get_in(String(WEB), host)
    if not held:
        return Optional[UpdateResult]()
    return held.value().beat.last_update.copy()


def _same(a: Optional[UpdateResult], b: Optional[UpdateResult]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


def _hear(mut state: FleetState, beat: Heartbeat, at: Int) raises:
    """`d1` heartbeats `web` again."""
    state.record_in(String(WEB), id("d1"), role("daemon"), beat.copy(), at)


def _expect(
    state: FleetState, kept: Optional[UpdateResult], aside: Optional[UpdateResult], what: String
) raises:
    """What the fleet keeps of `d1`'s report of `web` and what it has set aside."""
    var host = id("d1")
    assert_true(_same(_kept(state, host), kept), what + ": the kept report")
    assert_true(_same(state.set_aside_of(String(WEB), host), aside), what + ": the report set aside")


# Proves: a report set aside leaves the kept beat at once and is taken out of each later beat that carries it, updating or not,
# while its try still moves the next one past it; a beat with no report keeps it set aside; the same report heard again once the
# host was seen updating is the new order's verdict, kept, and ends the setting aside; and any other report ends it too.
# Catches: a stale report that comes back into the beat (`failed_here` again), a try that goes back to 1 once the report is
# taken out, a host whose new failure equal to the old one (a daemon that names no try) is set aside for ever, and a setting
# aside that outlives a new report.
def test_a_report_is_taken_out_of_each_beat_until_the_host_reports_again() raises:
    """A report set aside is taken out of each beat until the host reports again."""
    var old = UpdateResult(version("2.0"), Outcome.FAILED)
    var none = Optional[UpdateResult]()
    var state = _heard(web_beat(Optional[UpdateResult](old.copy()), False))
    var host = id("d1")
    var found = state.retryable(String(WEB), host)
    assert_true(Bool(found))
    assert_true(found.value().report == old)
    assert_false(found.value().already)
    state.set_aside(String(WEB), host)
    _expect(state, none, Optional[UpdateResult](old.copy()), "set aside")
    found = state.retryable(String(WEB), host)
    assert_true(Bool(found))
    assert_true(found.value().report == old)
    assert_true(found.value().already)

    _hear(state, web_beat(Optional[UpdateResult](old.copy()), False), 2)
    _expect(state, none, Optional[UpdateResult](old.copy()), "the same report, not updating")
    _hear(state, web_beat(none, False), 2)
    _expect(state, none, Optional[UpdateResult](old.copy()), "no report")
    _hear(state, web_beat(Optional[UpdateResult](old.copy()), True), 2)
    _expect(state, none, Optional[UpdateResult](old.copy()), "the same report, updating")
    _hear(state, web_beat(none, True), 2)
    _expect(state, none, Optional[UpdateResult](old.copy()), "updating, no report")
    _hear(state, web_beat(Optional[UpdateResult](old.copy()), False), 2)
    _expect(state, Optional[UpdateResult](old.copy()), none, "heard again after updating: the new order's verdict")

    var other = _heard(web_beat(Optional[UpdateResult](failed(3)), False))
    var second = id("d1")
    other.set_aside(String(WEB), second)
    assert_equal(other.fleet.next_try(String(WEB), second), 4)
    _hear(other, web_beat(Optional[UpdateResult](failed(3)), False), 2)
    assert_equal(other.fleet.next_try(String(WEB), second), 4)
    _hear(other, web_beat(none, True), 3)
    assert_true(_same(other.set_aside_of(String(WEB), second), Optional[UpdateResult](failed(3))))
    _hear(other, web_beat(Optional[UpdateResult](failed(4)), False), 4)
    assert_true(_same(other.set_aside_of(String(WEB), second), none))
    assert_true(_same(_kept(other, second), Optional[UpdateResult](failed(4))))


# Proves: a host whose report is no failure, or whose failure is of the version it runs, has nothing to retry, and setting
# aside there changes nothing; nor does it for a host or a service the fleet has no word of. An excluded host's failure, kept
# outside the service's hosts, can be set aside.
# Catches: a success or a running version's failure taken out of the beat, and a host the service no longer counts that can
# never be retried.
def test_only_a_failure_of_a_version_the_host_does_not_run_is_set_aside() raises:
    """Only a failure of a version the host does not run is set aside."""
    var done = UpdateResult(version("1.0"), Outcome.SUCCEEDED)
    var state = _heard(web_beat(Optional[UpdateResult](done.copy()), False))
    var host = id("d1")
    assert_false(Bool(state.retryable(String(WEB), host)))
    state.set_aside(String(WEB), host)
    assert_true(_same(_kept(state, host), Optional[UpdateResult](done.copy())))
    assert_false(Bool(state.set_aside_of(String(WEB), host)))
    assert_false(Bool(state.retryable(String(WEB), id("d9"))))
    state.set_aside(String(WEB), id("d9"))
    assert_false(Bool(state.retryable("db", host)))

    var quiet = _heard(web_beat(Optional[UpdateResult](), False))
    assert_false(Bool(quiet.retryable(String(WEB), host)))

    var runs_it: ServiceBeat = runs(String(WEB), "2.0")
    runs_it.health = Health.UNHEALTHY
    runs_it.last_update = Optional[UpdateResult](failed(1))
    var running = _heard(runs_it.as_heartbeat(Platform.LINUX_X86_64))
    assert_false(Bool(running.retryable(String(WEB), host)))
    var staged: ServiceBeat = runs(String(WEB), "2.0")
    staged.health = Health.ABSENT
    staged.last_update = Optional[UpdateResult](failed(1))
    var absent = _heard(staged.as_heartbeat(Platform.LINUX_X86_64))
    var found = absent.retryable(String(WEB), host)
    assert_true(Bool(found))
    assert_true(found.value().report == failed(1))
    assert_false(found.value().already)

    var outside = _heard(web_beat(Optional[UpdateResult](failed(1)), False))
    outside.fleet.forget_in(String(WEB), host)
    assert_false(Bool(outside.fleet.get_in(String(WEB), host)))
    found = outside.retryable(String(WEB), host)
    assert_true(Bool(found))
    assert_true(found.value().report == failed(1))
    outside.set_aside(String(WEB), host)
    assert_true(_same(outside.set_aside_of(String(WEB), host), Optional[UpdateResult](failed(1))))


# Proves: the current order shows its try and target, the id the coordinator named for that target (none when it named none, or
# named it for another target), an uninstall's own id, and nothing once the order has aged out while the host still heartbeats
# (a silent host keeps it).
# Catches: an order shown with the id of an earlier order to another version, an uninstall shown as an update, and an aged-out
# order still shown as current.
def test_the_current_order_shows_its_id_try_and_target_until_it_ages_out() raises:
    """The current order shows its id, try and target until it ages out."""
    var state = _heard(web_beat(Optional[UpdateResult](), False))
    var host = id("d1")
    assert_false(Bool(state.outstanding(String(WEB), host, 1)))
    state.name_order(String(WEB), host, version("3.0"), "update-old")
    state.fleet.order(String(WEB), host, version("2.0"), 1)
    var shown = state.outstanding(String(WEB), host, 1)
    assert_true(Bool(shown))
    assert_false(Bool(shown.value().order_id))
    assert_equal(shown.value().order_try, 1)
    assert_true(shown.value().target == version("2.0"))
    assert_false(shown.value().uninstall)
    state.name_order(String(WEB), host, version("2.0"), "update-new")
    shown = state.outstanding(String(WEB), host, 1)
    assert_equal(shown.value().order_id.value(), "update-new")
    var aged = 1 + ORDER_AGE
    _hear(state, web_beat(Optional[UpdateResult](), False), aged)
    assert_false(Bool(state.outstanding(String(WEB), host, aged)), "aged out")

    var other = _heard(web_beat(Optional[UpdateResult](), False))
    other.name_order(String(WEB), host, version("1.0"), "update-x")
    other.fleet.order_uninstall(String(WEB), host, version("1.0"), "uninstall-4", 1)
    var gone = other.outstanding(String(WEB), host, 1)
    assert_true(Bool(gone))
    assert_equal(gone.value().order_id.value(), "uninstall-4")
    assert_equal(gone.value().order_try, 1)
    assert_true(gone.value().target == version("1.0"))
    assert_true(gone.value().uninstall)


# Proves: a host the fleet forgets leaves nothing set aside or named behind, so a host that comes back with the same id is not
# ordered again over its own report.
# Catches: a setting aside that outlives the host it was for.
def test_a_forgotten_host_leaves_nothing_set_aside() raises:
    """A forgotten host leaves nothing set aside."""
    var state = _heard(web_beat(Optional[UpdateResult](failed(1)), False))
    var host = id("d1")
    state.set_aside(String(WEB), host)
    state.name_order(String(WEB), host, version("2.0"), "update-new")
    assert_true(state.release_if_final(host, 2))
    _hear(state, web_beat(Optional[UpdateResult](failed(1)), False), 3)
    assert_false(Bool(state.set_aside_of(String(WEB), host)))
    assert_true(_same(_kept(state, host), Optional[UpdateResult](failed(1))))
    state.fleet.order(String(WEB), host, version("2.0"), 3)
    var shown = state.outstanding(String(WEB), host, 3)
    assert_true(Bool(shown))
    assert_false(Bool(shown.value().order_id))


# Proves: a failure an operator acknowledged keeps its ack while its report is set aside (the host still makes that report; only
# the rules no longer read it), and the ack is dropped once the host reports anything else.
# Catches: an ack dropped because the report was set aside, which a restart of the coordinator, forgetting what was set aside,
# would turn back into a failed host that holds the plan.
def test_an_ack_stands_while_its_report_is_set_aside() raises:
    """An ack stands while its report is set aside."""
    var state = _heard(web_beat(Optional[UpdateResult](failed(1)), False))
    var host = id("d1")
    var marks = ServiceOps()
    marks.failure_acked.append(FailureAck(String("d1"), failed(1)))
    assert_equal(len(stale_acks(String(WEB), marks, state)), 0)
    state.set_aside(String(WEB), host)
    assert_equal(len(stale_acks(String(WEB), marks, state)), 0)
    _hear(state, web_beat(Optional[UpdateResult](failed(2)), False), 2)
    var dropped = stale_acks(String(WEB), marks, state)
    assert_equal(len(dropped), 1)
    assert_equal(dropped[0], "d1")


def _second_order(mut state: FleetState, host: HostId, at: Int) raises:
    """An order of `web` to 2.0 at `at`, named `update-x`."""
    state.fleet.order(String(WEB), host, version("2.0"), at)
    state.name_order(String(WEB), host, version("2.0"), "update-x")


# Proves: for a report set aside that names no try, a second order given since (the first went unanswered and aged out) makes
# the same report, heard again, the new order's verdict: it is kept and the setting aside ends. For a report that names its try,
# the same sequence leaves it set aside: the new try's verdict would differ from it.
# Catches: a daemon that names no try and fails the new order before a heartbeat says it is updating, whose failure is set aside
# for ever and which is ordered again at every order age.
def test_a_report_with_no_try_ends_once_a_second_order_was_given() raises:
    """A report with no try ends once a second order was given."""
    var no_try = failed(1)
    no_try.order_try = Optional[UInt64]()
    var cases = List[UpdateResult]()
    cases.append(no_try^)
    cases.append(failed(1))
    for i in range(len(cases)):
        var ended = i == 0
        var report = cases[i].copy()
        var state = _heard(web_beat(Optional[UpdateResult](report.copy()), False))
        var host = id("d1")
        state.set_aside(String(WEB), host)
        _second_order(state, host, 1)
        _second_order(state, host, 2)
        _hear(state, web_beat(Optional[UpdateResult](report.copy()), False), 3)
        assert_true(Bool(state.set_aside_of(String(WEB), host)), "a resend is no second order")
        # The host still heartbeats, so the first order has aged out and this one is a second.
        _hear(state, web_beat(Optional[UpdateResult](report.copy()), False), 1 + ORDER_AGE)
        _second_order(state, host, 1 + ORDER_AGE)
        _hear(state, web_beat(Optional[UpdateResult](report.copy()), False), 200)
        assert_equal(not Bool(state.set_aside_of(String(WEB), host)), ended)
        assert_equal(Bool(_kept(state, host)), ended)


# Proves: `set_aside_all` sets aside the failed report of each service it names and leaves the others as they are.
# Catches: a setting aside of the first service alone, and of a service that was not named.
def test_set_aside_all_sets_aside_each_service_named() raises:
    """`set_aside_all` sets aside each service named."""
    var state = FleetState(0, 0)
    var host = id("d1")
    var names = List[String]()
    names.append("web")
    names.append("db")
    var beat = web_beat(Optional[UpdateResult](failed(1)), False)
    for i in range(len(names)):
        state.record_in(names[i], host, role("daemon"), beat.copy(), 1)
    state.record_in("cache", host, role("daemon"), beat.copy(), 1)
    state.set_aside_all(names, host)
    assert_true(Bool(state.set_aside_of("web", host)))
    assert_true(Bool(state.set_aside_of("db", host)))
    assert_false(Bool(state.set_aside_of("cache", host)))


def _clears_by_itself() raises -> UpdateResult:
    """A failure of 2.0 before any change, for a reason the host clears by itself."""
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.phase = Optional[Phase](Phase.BEFORE_COMMIT)
    report.reason = Token.parse("busy")
    return report^


def _backoff() -> DeferBackoff:
    """Ten seconds for the first wait, doubled each time, at most forty."""
    return DeferBackoff(10, 2, 40)


# Proves: a failure the host can clear by itself is set aside by the coordinator once the backoff has passed since it was heard,
# the n-th failure in a row waiting `initial * factor^(n-1)` capped at the maximum; a report heard again is the same failure and
# one heard after the coordinator set the last aside is a new one; the run is shown while the coordinator retries it, with its
# failures, and ends when the host reports anything else.
# Catches: an automatic retry before its wait, a repeated resend counted as a new failure, a run that outlives a different
# report, and a failure the host cannot clear by itself retried.
def test_a_failure_the_host_clears_by_itself_is_set_aside_after_its_backoff() raises:
    """The coordinator retries a failure the host clears by itself after the backoff."""
    var state = _heard(web_beat(Optional[UpdateResult](_clears_by_itself()), False))
    var host = id("d1")
    var web = String(WEB)
    assert_false(state.retry_by_itself(web, host, _backoff(), 1), "heard at once: its wait has not passed")
    assert_false(Bool(state.failing(web, host)), "not yet set aside: no run is shown")
    assert_equal(state.failures_in_a_row(web, host).value(), 1)
    assert_false(state.retry_by_itself(web, host, _backoff(), 10), "a resend is the same failure, 9 seconds on")
    assert_equal(state.failures_in_a_row(web, host).value(), 1)
    assert_true(state.retry_by_itself(web, host, _backoff(), 11), "ten seconds after it was heard")
    assert_true(Bool(state.set_aside_of(web, host)))
    var run = state.failing(web, host)
    assert_true(Bool(run))
    assert_equal(run.value().failures, 1)
    assert_true(run.value().report == _clears_by_itself())

    # The host runs the new order and fails it the same way: a new failure, which waits twice as long.
    _hear(state, web_beat(Optional[UpdateResult](), True), 12)
    _hear(state, web_beat(Optional[UpdateResult](_clears_by_itself()), False), 13)
    assert_false(state.retry_by_itself(web, host, _backoff(), 13))
    assert_equal(state.failures_in_a_row(web, host).value(), 2)
    assert_false(Bool(state.failing(web, host)), "the run's last failure is shown only once it is set aside")
    assert_false(state.retry_by_itself(web, host, _backoff(), 32))
    assert_true(state.retry_by_itself(web, host, _backoff(), 33))

    # Another report ends the run.
    _hear(state, web_beat(Optional[UpdateResult](UpdateResult(version("1.0"), Outcome.SUCCEEDED)), False), 40)
    assert_false(state.retry_by_itself(web, host, _backoff(), 40))
    assert_false(Bool(state.failures_in_a_row(web, host)))
    assert_false(Bool(state.failing(web, host)))


# Proves: a failure the host cannot clear by itself, a service the fleet has no word of from the host, and a host that runs the
# version it failed are never retried by the coordinator, and a failure of another version starts a run of its own.
# Catches: an operator's decision (a failure after the commit) retried by itself, a retry of nothing, and a run counted across
# two versions.
def test_a_failure_the_host_cannot_clear_by_itself_is_never_retried() raises:
    """The coordinator retries nothing the host cannot clear by itself."""
    var after = UpdateResult(version("2.0"), Outcome.FAILED)
    after.phase = Optional[Phase](Phase.AFTER_COMMIT)
    after.reason = Token.parse("busy")
    var state = _heard(web_beat(Optional[UpdateResult](after^), False))
    var host = id("d1")
    var web = String(WEB)
    assert_false(state.retry_by_itself(web, host, _backoff(), 1000))
    assert_false(state.retry_by_itself("db", host, _backoff(), 1000))
    assert_false(state.retry_by_itself(web, id("d9"), _backoff(), 1000))

    var runs_it: ServiceBeat = runs(web, "2.0")
    runs_it.last_update = Optional[UpdateResult](_clears_by_itself())
    var running = _heard(runs_it.as_heartbeat(Platform.LINUX_X86_64))
    assert_false(running.retry_by_itself(web, host, _backoff(), 1000))

    var first = _heard(web_beat(Optional[UpdateResult](_clears_by_itself()), False))
    assert_false(first.retry_by_itself(web, host, _backoff(), 1))
    var third = _clears_by_itself()
    third.target = version("3.0")
    _hear(first, web_beat(Optional[UpdateResult](third^), False), 2)
    assert_false(first.retry_by_itself(web, host, _backoff(), 2))
    assert_equal(first.failures_in_a_row(web, host).value(), 1, "a new version starts the count again")


# Proves: how many times in a row a host declined a version is read from the deferrals the fleet heard, for the version it
# declined and for no other.
# Catches: a streak read for another version, and one for a host that declined nothing.
def test_a_declined_version_is_counted_in_a_row() raises:
    """The streak of a host that declined a version is read from the fleet."""
    var beat = web_beat(Optional[UpdateResult](), False)
    beat.deferred = Optional[DeferredReport](DeferredReport(version("2.0"), Token.parse("busy").value().copy(), 0))
    var state = _heard(beat^)
    var host = id("d1")
    var streak = state.declined_in_a_row(String(WEB), host, version("2.0"))
    assert_true(Bool(streak))
    assert_equal(streak.value().reason.as_str(), "busy")
    assert_equal(streak.value().episodes, 1)
    assert_false(Bool(state.declined_in_a_row(String(WEB), host, version("3.0"))))
    assert_false(Bool(state.declined_in_a_row(String(WEB), id("d9"), version("2.0"))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
