# =============================================================================
# test_alerts_types.mojo -- the types of an alert (alerts.mojo) and the facts of the enrollment store (enrollment_facts.mojo): the order
# of a subject, the printed forms, the sort and the answer `Alerts.List` gives of an alert.
# =============================================================================
#
# Ports: nothing from the Rust tests by name; the Rust reaches these types through the whole `derive` and its tests of the answer.
#
# New: `test_a_subject_orders_by_kind_then_each_field_in_bytes`, `test_alerts_print_their_parts`,
# `test_the_alerts_are_sorted_by_subject_and_one_of_each_subject_is_kept`, `test_an_alert_is_answered_with_its_own_severity_else_its_kinds`,
# `test_the_facts_of_the_enrollment_store_start_empty_and_print` and `test_an_observation_long_before_the_epoch_reads_no_window`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_proto.host_health import HostHealth
from hostkeeper_proto.operator import AlertKind, AlertSeverity

from hostkeeper_coordinator_alerts.alerts import (
    Alert,
    At,
    Observed,
    Said,
    Subject,
    alert_proto,
    log_alert,
    sorted_alerts,
)
from hostkeeper_coordinator_alerts.enrollment_facts import EnrollmentFacts, Waiting
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import derive
from hostkeeper_coordinator_alerts.testing_alerts import facts_of, event
from hostkeeper_coordinator_alerts.hardware_record import Record


def _alert(kind: Kind, host: String, message: String) -> Alert:
    return Alert(Subject.of(kind, host=host), message, Said())


# Proves: a subject orders by its kind first, then its service, host, version, request, other host, group and finding, each in
# bytes (`B` before `a`, a prefix before what it prefixes), equals itself only, and is equal to a copy.
# Catches: a field left out of the order, which would drop one of two alerts as the same, and an order by locale.
def test_a_subject_orders_by_kind_then_each_field_in_bytes() raises:
    var base = Subject.of(Kind.HALT)
    assert_true(base == Subject.of(Kind.HALT))
    assert_false(base != Subject.of(Kind.HALT))
    assert_true(base < Subject.of(Kind.WAITING_FOR_OPERATOR))
    assert_false(Subject.of(Kind.WAITING_FOR_OPERATOR) < base)
    var fields = List[Subject]()
    fields.append(Subject.of(Kind.HALT, service="b"))
    fields.append(Subject.of(Kind.HALT, host="b"))
    fields.append(Subject.of(Kind.HALT, version="b"))
    fields.append(Subject.of(Kind.HALT, request="b"))
    fields.append(Subject.of(Kind.HALT, other_host="b"))
    fields.append(Subject.of(Kind.HALT, group="b"))
    fields.append(Subject.of(Kind.HALT, finding="b"))
    for i in range(len(fields)):
        assert_true(base < fields[i], String(i))
        assert_true(fields[i] != base, String(i))
        assert_equal(base.compare(fields[i]), -1)
        assert_equal(fields[i].compare(base), 1)
    # The fields are compared in order: a later field does not outweigh an earlier one.
    assert_true(fields[6] < fields[0])
    assert_true(Subject.of(Kind.HALT, host="B") < Subject.of(Kind.HALT, host="a"))
    assert_true(Subject.of(Kind.HALT, host="d1") < Subject.of(Kind.HALT, host="d10"))


# Proves: a subject, a word of a host, an alert and an observation time print what they hold.
# Catches: a printed form that drops a field.
def test_alerts_print_their_parts() raises:
    var said = Said()
    said.reason = "busy"
    said.severity = Optional[AlertSeverity](AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL))
    said.events.append("sel:1")
    var alert = Alert(Subject.of(Kind.FAILED_UPDATE, service="kbf", host="d1", version="2.0"), "d1 failed", said.copy())
    var text = String(alert)
    assert_true("failed_update" in text)
    assert_true("service kbf, host d1, version 2.0" in text)
    assert_true('"d1 failed"' in text)
    assert_true("reason busy" in text)
    assert_true("events sel:1" in text)
    assert_true("severity 1" in text)
    assert_equal(String(At(5, 7)), "At(now 5, unix 7)")
    assert_true(At(5, 7) == At(5, 7))
    assert_true(At(5, 7) != At(5, 8))
    var other = said.copy()
    other.severity = Optional[AlertSeverity](AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING))
    assert_true(said != other)
    other.severity = Optional[AlertSeverity]()
    assert_true(said != other)
    assert_true(other != Said())
    log_alert(alert)


# Proves: the alerts are sorted by subject, those of one subject keep the order they were given and only the first is kept, and a
# sort of none or one is itself.
# Catches: a sort that is not stable (the alert kept of two of a subject would change between observations) and a duplicate kept.
def test_the_alerts_are_sorted_by_subject_and_one_of_each_subject_is_kept() raises:
    var alerts = List[Alert]()
    alerts.append(_alert(Kind.SILENT_HOST, "d2", "first d2"))
    alerts.append(_alert(Kind.HALT, "d9", "halt"))
    alerts.append(_alert(Kind.SILENT_HOST, "d1", "d1"))
    alerts.append(_alert(Kind.SILENT_HOST, "d2", "second d2"))
    alerts.append(_alert(Kind.HALT, "d3", "halt d3"))
    alerts.append(_alert(Kind.SILENT_HOST, "d3", "d3"))
    alerts.append(_alert(Kind.HALT, "d1", "halt d1"))
    var sorted = sorted_alerts(alerts^)
    var messages = List[String]()
    for i in range(len(sorted)):
        messages.append(sorted[i].message.copy())
    assert_equal(messages, ["halt d1", "halt d3", "halt", "d1", "first d2", "d3"])
    assert_equal(len(sorted_alerts(List[Alert]())), 0)
    var one = List[Alert]()
    one.append(_alert(Kind.HALT, "d1", "only"))
    assert_equal(len(sorted_alerts(one^)), 1)


# Proves: `Alerts.List` answers an alert with its own severity when it carries one, else its kind's, with each field of the subject
# and of what the host said in the field of its name, and the time it was first observed.
# Catches: a severity dropped in the answer, and two fields of the subject crossed.
def test_an_alert_is_answered_with_its_own_severity_else_its_kinds() raises:
    var said = Said()
    said.reason = "r"
    said.detail = "d"
    said.tries = 3
    said.since_unix = 11
    said.last_seen_unix = 12
    said.acknowledged = True
    said.likely_cause = "cause"
    said.events.append("e1")
    var subject = Subject.of(
        Kind.DUPLICATE_CLAIM_PENDING,
        service="s",
        host="h",
        version="v",
        request="q",
        other_host="o",
        group="g",
        finding="f",
    )
    var plain = alert_proto(Observed(Alert(subject.copy(), "m", said.copy()), 99))
    assert_equal(plain.kind.number(), AlertKind.ALERT_KIND_DUPLICATE_CLAIM_PENDING)
    assert_equal(plain.severity.number(), AlertSeverity.ALERT_SEVERITY_WARNING)
    assert_equal(plain.host_id, "h")
    assert_equal(plain.service, "s")
    assert_equal(plain.version, "v")
    assert_equal(plain.message, "m")
    assert_equal(plain.first_observed_unix, 99)
    assert_equal(plain.request_id, "q")
    assert_equal(plain.other_host_id, "o")
    assert_equal(plain.host_group, "g")
    assert_equal(plain.reason, "r")
    assert_equal(plain.detail, "d")
    assert_equal(plain.tries, 3)
    assert_equal(plain.since_unix, 11)
    assert_equal(plain.last_seen_unix, 12)
    assert_true(plain.acknowledged)
    assert_equal(plain.likely_cause, "cause")
    assert_equal(plain.events, ["e1"])
    assert_equal(plain.finding, "f")
    said.severity = Optional[AlertSeverity](AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL))
    var own = alert_proto(Observed(Alert(subject.copy(), "m", said^), 99))
    assert_equal(own.severity.number(), AlertSeverity.ALERT_SEVERITY_CRITICAL)


# Proves: the facts of an enrollment store start empty, a pending request equals itself and prints its id, and the facts hold what is
# put in them.
# Catches: facts of a coordinator with no enrollment that hold a request nobody posted.
def test_the_facts_of_the_enrollment_store_start_empty_and_print() raises:
    var facts = EnrollmentFacts()
    assert_equal(len(facts.waiting), 0)
    assert_equal(len(facts.duplicates), 0)
    assert_false(Bool(facts.server_not_after))
    assert_equal(len(facts.prerequisites), 0)
    assert_equal(len(facts.wanted), 0)
    assert_false(facts.health.read)
    var request = Waiting("ab", 5, Optional[String]("d1"), False, Optional[String]())
    assert_true(request == Waiting("ab", 5, Optional[String]("d1"), False, Optional[String]()))
    assert_true(request != Waiting("ab", 5, Optional[String](), False, Optional[String]()))
    assert_true(request != Waiting("ab", 5, Optional[String]("d1"), True, Optional[String]()))
    assert_equal(String(request), "Waiting(ab, posted 5)")
    facts.waiting.append(request^)
    assert_equal(len(facts.waiting), 1)


# Proves: an observation at a unix time earlier than a window reads the window from the start of time, not from before it.
# Catches: a window that wraps below zero and stands for every record.
def test_an_observation_long_before_the_epoch_reads_no_window() raises:
    var record = Record()
    record.event_id = "sel:1"
    record.time_unix = 0
    record.boot_id = "b1"
    record.component = "memory"
    record.subject = "DIMM D1"
    record.severity = "warning"
    record.state = "event"
    record.source = "sel"
    record.code = "ecc"
    var records = List[Record]()
    records.append(record^)
    var facts = facts_of(records, Optional[HostHealth]())
    assert_equal(len(derive(OpsState(), facts, At(0, 5))), 1)
    assert_equal(len(derive(OpsState(), facts, At(0, 7 * 24 * 3600 + 1))), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
