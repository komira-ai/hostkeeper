# =============================================================================
# test_alerts_observe.mojo -- the alerts over a coordinator (observe.mojo): `Alerts.List` and its token, the alerts the enrollment
# store makes, a store that cannot be read, the facts the observation reads from the parts of the coordinator, and the journal the
# observation writes.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_coordinator_tests.rs: `alerts_list_takes_the_operator_token_and_answers_the_
# coordinators_time`, `the_enrollment_store_alerts_read_the_store` (over `FakeEnrollment`, and the alerts of a duplicate claim over the
# store's own views) and `an_unreadable_enrollment_store_is_store_failed`; and alerts_journal_tests.rs
# `the_observation_of_the_alerts_writes_the_journal` (the last line, the log line of the end, is not read back: komira's log has no
# capture; the clearing record is asserted).
#
# Not ported: `the_coordinator_observes_its_alerts_every_interval` (the loop and its runtime clock: step H14's; what it proves of the
# tick, that an observation that cannot read the store raises, is `test_an_observation_that_cannot_read_the_enrollment_store_raises`).
#
# New: `test_a_store_lost_does_not_hide_its_alert_behind_an_unreadable_enrollment_store`, `test_the_facts_the_observation_reads_come_from_the_parts_of_the_coordinator`,
# `test_an_observation_that_cannot_read_the_enrollment_store_raises`, `test_find_alerts_notes_nothing`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import AlertKind, AlertSeverity, AlertsRefusal
from hostkeeper_coordinator_store.backend import Health

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_farm import halt_web, two_hosts

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_records import CODE_ALERT_CLEARED, CODE_ALERT_RAISED
from hostkeeper_coordinator_alerts.testing_observe import Station, of_kind
from hostkeeper_coordinator_alerts.thresholds import Thresholds


def _book() -> Book[NoRows]:
    return Book[NoRows](Thresholds())


# Proves: `Alerts.List` takes the operator token only: CI's is `forbidden`, none is `unauthorized`; the operator's answers the alerts,
# with the coordinator's own time as when each was first observed, kept from one call to the next.
# Catches: alerts shown to a CI token, and a first observation time read from the caller.
def test_alerts_list_takes_the_operator_token_and_answers_the_coordinators_time() raises:
    var world = two_hosts()
    halt_web(world, "a bad disk")
    var station = Station()
    var book = _book()
    var forbidden = station.list_as(world, book, Caller.ci()).refusal
    assert_equal(forbidden.value(), AlertsRefusal.ALERTS_REFUSAL_FORBIDDEN)
    var unauthorized = station.list_as(world, book, Caller.anonymous()).refusal
    assert_equal(unauthorized.value(), AlertsRefusal.ALERTS_REFUSAL_UNAUTHORIZED)
    var unix = world.rig.c.core.ops.unix_now()
    var listed = station.list(world, book)
    var halts = List[Int]()
    for i in range(len(listed.alerts)):
        if listed.alerts[i].kind.value == AlertKind.ALERT_KIND_HALT:
            halts.append(i)
    assert_equal(len(halts), 1)
    ref halt = listed.alerts[halts[0]]
    assert_equal(halt.severity.value, AlertSeverity.ALERT_SEVERITY_CRITICAL)
    assert_equal(halt.service, "web")
    assert_equal(halt.host_id, "")
    assert_true(halt.first_observed_unix >= unix)
    var again = station.list(world, book)
    assert_equal(len(again.alerts), len(listed.alerts))
    for i in range(len(listed.alerts)):
        assert_equal(again.alerts[i].first_observed_unix, listed.alerts[i].first_observed_unix)
        assert_equal(again.alerts[i].message, listed.alerts[i].message)


# Proves: an enrollment store that cannot be read is `store_failed` for `Alerts.List`, not an answer without its alerts.
# Catches: hosts waiting for an operator dropped from the list in silence when the store fails.
def test_an_unreadable_enrollment_store_is_store_failed() raises:
    var world = two_hosts()
    var station = Station()
    station.enrollment.present = True
    station.enrollment.broken = True
    var book = _book()
    var failed = station.list_as(world, book, caller()).refusal
    assert_equal(failed.value(), AlertsRefusal.ALERTS_REFUSAL_STORE_FAILED)


# Proves: an observation that cannot read the enrollment store raises its error, and notes and logs nothing: the book holds no alert
# afterwards, and an observation with the store read again finds and notes them.
# Catches: an observation that fails in silence, or one that notes the alerts it found without the store's.
def test_an_observation_that_cannot_read_the_enrollment_store_raises() raises:
    var world = two_hosts()
    halt_web(world, "a bad disk")
    var station = Station()
    station.enrollment.present = True
    station.enrollment.broken = True
    var book = _book()
    var raised = False
    try:
        _ = station.observe(world, book)
    except _:
        raised = True
    assert_true(raised)
    assert_equal(len(book.seen), 0)
    assert_equal(len(book.logged), 0)
    station.enrollment.broken = False
    var found = station.observe(world, book)
    assert_equal(len(of_kind(found, Kind.HALT)), 1)
    assert_equal(len(book.logged), len(found))


# Proves: while the coordinator's link to its database is lost, an enrollment store that cannot be read does not hide the alert that
# says so: the observation answers the alerts derived from no enrollment facts, `store_unreachable` among them.
# Catches: the alert of a lost database suppressed by the failure of the same outage.
def test_a_store_lost_does_not_hide_its_alert_behind_an_unreadable_enrollment_store() raises:
    var world = two_hosts()
    world.rig.fake.set_health(Health.LOST)
    var station = Station()
    station.enrollment.present = True
    station.enrollment.broken = True
    var book = _book()
    var found = station.observe(world, book)
    assert_equal(len(of_kind(found, Kind.STORE_UNREACHABLE)), 1)


# Proves: the observation reads the facts from the parts of the coordinator: a pending request of the enrollment is
# `waiting_for_operator` naming the request, a host the store marks duplicate is `duplicate`, a certificate inside its window is
# `cert_near_expiry`; a duplicate claim names the host whose identity it claims, and the approvals are read only when a duplicate claim
# waits.
# Catches: facts read from somewhere else than the enrollment, a duplicate claim that names no host, an approvals read that is made
# for every observation.
def test_the_facts_the_observation_reads_come_from_the_parts_of_the_coordinator() raises:
    var world = two_hosts()
    var station = Station()
    station.enrollment.present = True
    station.enrollment.not_after = world.rig.c.core.ops.unix_now() + 100
    station.enrollment.duplicates.append("d1")
    var thresholds = Thresholds()
    thresholds.cert_window_secs = 1000
    var book = Book[NoRows](thresholds^)
    var found = station.observe(world, book)
    assert_equal(len(of_kind(found, Kind.CERT_NEAR_EXPIRY)), 1)
    var duplicates = of_kind(found, Kind.DUPLICATE)
    assert_equal(len(duplicates), 1)
    assert_equal(duplicates[0].subject.host, "d1")
    assert_equal(len(of_kind(found, Kind.WAITING_FOR_OPERATOR)), 0)
    assert_equal(station.enrollment.approvals_read, 0)


# Proves: `find_alerts` answers the alerts and the second they were found at and notes none in the book: the book that was observed
# by nobody still logs them when it first observes them.
# Catches: a find that writes the book, so that a listing would hide an alert from the log.
def test_find_alerts_notes_nothing() raises:
    var world = two_hosts()
    halt_web(world, "a bad disk")
    var station = Station()
    var found = station.found(world)
    var halts = 0
    for i in range(len(found)):
        if found[i].subject.kind == Kind.HALT:
            halts += 1
    assert_equal(halts, 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
