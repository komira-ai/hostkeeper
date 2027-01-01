# =============================================================================
# test_host_health.mojo -- what the coordinator does with the health of a heartbeat (host_health.hear_health): the feature that gates it,
# what is written, kept and judged, what is dropped, and what each failure of the log or the baselines leaves.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/host_health_tests.rs: `the_feature_is_advertised_offered_and_gates_health_written`,
# `a_heard_health_is_written_named_kept_and_judged`, `nothing_is_heard_without_the_announcement_the_advertisement_or_a_health`,
# `a_health_over_a_bound_is_dropped_whole_and_counted`, `a_log_that_cannot_be_written_names_no_record_and_the_health_is_kept`,
# `baselines_that_cannot_be_read_do_not_stop_the_records`, `the_reports_are_kept_by_host_and_forgotten` and
# `a_health_with_no_sources_keeps_the_sources_before_it`; and the helper `host_health_v1_is_acted_on`, which the Rust's gRPC tests call,
# as `a_daemon_that_announces_the_feature_is_acted_on`. Each test's coordinator reads a fixed time.
#
# Not ported: the gRPC tests of grpc/tests/host_health.rs (`the_feature_is_advertised_and_offered_and_gates_the_answer_field`,
# `a_heartbeat_with_health_is_answered_with_the_records_it_wrote`,
# `nothing_is_kept_for_a_daemon_that_did_not_announce_it_or_a_coordinator_that_does_not_advertise_it`,
# `a_health_over_a_bound_is_dropped_whole_and_counted`, `the_incident_is_one_capacity_short_record_naming_16_gib`,
# `retiring_a_host_forgets_its_last_health` and `the_incidents_crash_loop_names_the_short_memory_as_its_likely_cause`): they drive
# the transport or the decision's crash loop (step H11's); the retirement's forgetting is `forget_host`'s test, in test_host_reports.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import encode_proto

from hostkeeper_proto.host_health import HardwareEvent, HostHealth, SourceState, SourceStatus

from hostkeeper_coordinator_fleet.consts import HOST_HEALTH_FEATURE
from hostkeeper_coordinator_fleet.features import FEATURES, GATED_FIELDS, OFFERED, offered, sends
from hostkeeper_coordinator_fleet.testing import who

from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig

from hostkeeper_coordinator_alerts.baseline_store import BaselineFailure, BaselineStore, MemoryBaselines
from hostkeeper_coordinator_alerts.hardware_log import MemoryLog
from hostkeeper_coordinator_alerts.host_health import FACT, FEATURE, HealthReports, hear_health
from hostkeeper_coordinator_alerts.log_records import host_records
from hostkeeper_coordinator_alerts.testing_baseline import Broken, Unwritable, rig_at_now
from hostkeeper_coordinator_alerts.testing_hardware import event, health, host


def _same(a: HostHealth, b: HostHealth) raises -> Bool:
    """Whether two healths are the same message."""
    return encode_proto(a) == encode_proto(b)


def _logged(log: MemoryLog, id: String) raises -> List[String]:
    """The ids of the records of `id`'s log."""
    var out = List[String]()
    var written = host_records(log, host(id))
    for i in range(len(written)):
        out.append(written[i].event_id.copy())
    return out^


def _events(*ids: String) raises -> List[String]:
    var out = List[String]()
    for id in ids:
        out.append(id)
    return out^


def _heard[
    S: BaselineStore
](
    rig: GroupsRig, log: MemoryLog, store: S, mut reports: HealthReports, id: String, announced: Bool, sent: HostHealth
) raises -> List[String]:
    """The ids of the records written by the health `sent` of the host `id`, as its heartbeat over gRPC carries it."""
    return hear_health(
        rig.c.core, FakeEnrolled(), log, store, reports, who(id, "storage"), announced, Optional[HostHealth](sent.copy())
    )


def _silent[
    S: BaselineStore
](rig: GroupsRig, log: MemoryLog, store: S, mut reports: HealthReports, id: String) raises -> List[String]:
    """What a heartbeat of the host `id` that carries no health writes."""
    return hear_health(rig.c.core, FakeEnrolled(), log, store, reports, who(id, "storage"), True, Optional[HostHealth]())


# Proves: the feature is `host-health-v1`, advertised and offered by this coordinator (to an agent that names it or not), and the
# answer's field `health_written` goes only to an agent that agreed it.
# Catches: a feature that is advertised and not offered (a daemon would never name it), and a field sent to an agent that would read it
# strictly and refuse it.
def test_the_feature_is_advertised_offered_and_gates_health_written() raises:
    assert_equal(String(FEATURE), "host-health-v1")
    assert_equal(String(HOST_HEALTH_FEATURE), "host-health-v1")
    assert_true(String(FEATURE) in FEATURES())
    assert_true(String(FEATURE) in OFFERED())
    assert_true(offered(String(FEATURE), True))
    assert_true(offered(String(FEATURE), False))
    var gated = False
    var fields = GATED_FIELDS()
    for i in range(len(fields)):
        if fields[i].field == "health_written" and fields[i].feature == String(FEATURE):
            gated = True
    assert_true(gated)
    assert_true(not sends("health_written", Optional[List[String]]()))
    assert_true(not sends("health_written", Optional[List[String]](_events("halt-v1"))))
    assert_true(sends("health_written", Optional[List[String]](_events(String(FEATURE)))))


# Proves: a daemon that announces the feature has its health written, named and logged; one that does not announce it has nothing
# written.
# Catches: a health read from a daemon that never said it sends one.
def test_a_daemon_that_announces_the_feature_is_acted_on() raises:
    var rig = rig_at_now()
    var store = MemoryBaselines()
    var log = MemoryLog()
    var reports = HealthReports()
    var sent = health([event("sel:01a4@1790000000")])
    assert_equal(_heard(rig, log, store, reports, "d1", True, sent), ["sel:01a4@1790000000"])
    assert_equal(_logged(log, "d1"), ["sel:01a4@1790000000"])
    assert_equal(len(_heard(rig, log, store, reports, "d2", False, sent)), 0)
    assert_equal(len(_logged(log, "d2")), 0)


# Proves: a heard health is written to the host's log, its records named in the answer, kept as the host's last, and judged (the
# baseline holds the boot); a second health is answered with its records (the one the log holds already too), replaces the first, and
# writes the record it repeats once.
# Catches: a health that is written and not kept or not judged, and a record written twice for a daemon that sends it again.
def test_a_heard_health_is_written_named_kept_and_judged() raises:
    var rig = rig_at_now()
    var store = MemoryBaselines()
    var log = MemoryLog()
    var reports = HealthReports()
    var first = health([event("sel:01"), event("sel:02")])
    assert_equal(_heard(rig, log, store, reports, "s1", True, first), ["sel:01", "sel:02"])
    assert_true(_same(reports.last(host("s1")).value(), first))
    assert_equal(len(_logged(log, "s1")), 2)
    assert_equal(store.get("s1").value().boot_id, "b7c1")

    var second = health([event("sel:02")])
    assert_equal(_heard(rig, log, store, reports, "s1", True, second), ["sel:02"])
    assert_true(_same(reports.last(host("s1")).value(), second))
    assert_equal(len(_logged(log, "s1")), 2)


# Proves: nothing is heard without the daemon's announcement, without this coordinator's advertisement of the feature, or without a
# health: nothing is written, kept or judged; and a heartbeat with no health leaves the last one kept.
# Catches: a health read from a coordinator that does not advertise the feature, and a heartbeat with none that forgets the last.
def test_nothing_is_heard_without_the_announcement_the_advertisement_or_a_health() raises:
    var rig = rig_at_now()
    var store = MemoryBaselines()
    var log = MemoryLog()
    var reports = HealthReports()
    var sent = health([event("sel:01")])
    assert_equal(len(_heard(rig, log, store, reports, "s1", False, sent)), 0)
    assert_equal(len(reports.hosts()), 0)
    assert_equal(len(_logged(log, "s1")), 0)
    assert_equal(len(store.all()), 0)

    var other = rig_at_now()
    var others = List[String]()
    for name in FEATURES():
        if name != String(FEATURE):
            others.append(name.copy())
    other.c.core.features = others^
    assert_equal(len(_heard(other, log, store, reports, "s1", True, sent)), 0)
    assert_equal(len(reports.hosts()), 0)
    assert_equal(len(_logged(log, "s1")), 0)
    assert_equal(len(store.all()), 0)

    assert_equal(len(_silent(rig, log, store, reports, "s1")), 0)
    assert_equal(_heard(rig, log, store, reports, "s1", True, sent), ["sel:01"])
    assert_equal(len(_silent(rig, log, store, reports, "s1")), 0)
    assert_true(_same(reports.last(host("s1")).value(), sent))


# Proves: a health that breaks a bound (7 records where 6 are the most) is dropped whole and counted as the dropped fact `health`:
# none of its records is named or written, nothing is kept or judged.
# Catches: a health over a bound that is half written, and one that is not counted.
def test_a_health_over_a_bound_is_dropped_whole_and_counted() raises:
    var rig = rig_at_now()
    var store = MemoryBaselines()
    var log = MemoryLog()
    var reports = HealthReports()
    var events = List[HardwareEvent]()
    for n in range(7):
        events.append(event("sel:0" + String(n)))
    assert_equal(rig.c.core.extras_dropped(String(FACT)), 0)
    assert_equal(len(_heard(rig, log, store, reports, "s1", True, health(events^))), 0)
    assert_equal(rig.c.core.extras_dropped(String(FACT)), 1)
    assert_equal(len(_logged(log, "s1")), 0)
    assert_equal(len(reports.hosts()), 0)
    assert_equal(len(store.all()), 0)


# Proves: a log that cannot be written names no record in the answer, and the health is still kept and judged.
# Catches: a record named written that is not, and a health lost because its records could not be written.
def test_a_log_that_cannot_be_written_names_no_record_and_the_health_is_kept() raises:
    var rig = rig_at_now()
    var store = MemoryBaselines()
    var reports = HealthReports()
    var sent = health([event("sel:01")])
    var heard = hear_health(
        rig.c.core, FakeEnrolled(), Unwritable(), store, reports, who("s1", "storage"), True, Optional[HostHealth](sent.copy())
    )
    assert_equal(len(heard), 0)
    assert_true(_same(reports.last(host("s1")).value(), sent))
    assert_true(Bool(store.get("s1")))


# Proves: baselines that cannot be read do not stop the records: they are written and named, the health is kept.
# Catches: a baseline store that is down that stops a host's hardware records.
def test_baselines_that_cannot_be_read_do_not_stop_the_records() raises:
    var rig = rig_at_now()
    var log = MemoryLog()
    var reports = HealthReports()
    var sent = health([event("sel:01")])
    assert_equal(_heard(rig, log, Broken(reads=True), reports, "s1", True, sent), ["sel:01"])
    assert_equal(_logged(log, "s1"), ["sel:01"])
    assert_true(_same(reports.last(host("s1")).value(), sent))


def _boot_health(boot: String) raises -> HostHealth:
    var out = health(List[HardwareEvent]())
    out.boot_id = boot.copy()
    return out^


# Proves: the reports are kept by host, in the order of the hosts' ids, the last of a host replaces the one before, and a host that is
# forgotten has none while another's stays.
# Catches: a report kept under another host, and a forget that drops the wrong host.
def test_the_reports_are_kept_by_host_and_forgotten() raises:
    var reports = HealthReports()
    var a = host("a-1")
    var b = host("b-1")
    assert_true(not reports.last(a))
    var first = _boot_health("b1")
    var second = _boot_health("b2")
    reports.note(a, first.copy())
    reports.note(b, second.copy())
    assert_equal(reports.hosts(), ["a-1", "b-1"])
    assert_true(_same(reports.last(a).value(), first))
    assert_true(_same(reports.last(b).value(), second))
    reports.note(a, second.copy())
    assert_true(_same(reports.last(a).value(), second))
    reports.forget(a)
    assert_equal(reports.hosts(), ["b-1"])
    assert_true(not reports.last(a))
    reports.forget(a)
    assert_equal(len(reports.hosts()), 1)


def _in_boot(boot: String, var sources: List[SourceState]) raises -> HostHealth:
    var out = _boot_health(boot)
    out.sources = sources^
    return out^


def _source(name: String, status: Int) raises -> SourceState:
    return SourceState(name, SourceStatus(status), String())


# Proves: a health that lists no sources keeps the sources of the one before it, a health that lists some replaces them, and a host
# with no health before it keeps none.
# Catches: the sources of a host forgotten at each heartbeat that does not repeat them, and one host's sources given to another.
def test_a_health_with_no_sources_keeps_the_sources_before_it() raises:
    var reports = HealthReports()
    var a = host("a-1")
    var b = host("b-1")
    var unsupported = List[SourceState]()
    unsupported.append(_source("rasdaemon", SourceStatus.SOURCE_STATUS_UNSUPPORTED))
    reports.note(b, _in_boot("b0", List[SourceState]()))
    assert_true(_same(reports.last(b).value(), _in_boot("b0", List[SourceState]())))
    reports.note(a, _in_boot("b1", unsupported.copy()))
    reports.note(a, _in_boot("b2", List[SourceState]()))
    assert_true(_same(reports.last(a).value(), _in_boot("b2", unsupported.copy())))
    assert_true(_same(reports.last(b).value(), _in_boot("b0", List[SourceState]())))
    var read = List[SourceState]()
    read.append(_source("smart", SourceStatus.SOURCE_STATUS_OK))
    reports.note(a, _in_boot("b2", read.copy()))
    assert_true(_same(reports.last(a).value(), _in_boot("b2", read.copy())))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
