# =============================================================================
# test_alerts_log_list.mojo -- the alerts of host health over a coordinator: what `Alerts.List` answers of them, the facts read of the
# hosts heard, and when a host was last heard (log_alerts.mojo, alerts.mojo).
# =============================================================================
#
# Ports the three tests of crates/hostkeeper-coordinator/src/alerts_log_list_tests.rs:
# `the_list_answers_the_finding_the_records_the_severity_and_when_the_host_was_heard` (its host-health half: see below),
# `the_facts_hold_each_heard_hosts_log_and_say_when_a_log_was_not_read` and
# `an_alert_is_last_seen_when_its_host_was_last_heard_else_at_the_observation`.
#
# The listing is `World.listed` (testing_world.mojo): the alerts of host health of the facts a coordinator reads, by subject, stamped
# with when each host was last heard, as the generated `Alert` answers them, first observed at the time of the observation.
#
# Not ported here: the `silent_host` alert that the Rust's listing also answers for `d1` (its derivation, `silent_hosts`, is the
# maintenance alerts' and the whole `derive`'s: test_alerts_observe_more.mojo asserts it in its listing test, with the alert of `d1`
# silent at +400 s and critical, last seen at `NOW`). `Alerts.List` itself (its token, the book's first-observed times) is in
# test_alerts_observe.mojo and test_alerts_observe_rows.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import AlertKind, AlertSeverity

from hostkeeper_wire import HostId


from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_wire import Platform

from hostkeeper_coordinator_alerts.alerts import Alert, At, Said, Subject
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import stamp_last_seen
from hostkeeper_coordinator_alerts.testing_alerts import one_record, filesystem, health_in, host
from hostkeeper_coordinator_alerts.testing_world import NOW, World


def _ecc() -> Record:
    """A critical memory record `sel:1` of a host, sent a minute before `NOW`, from the source `sel`."""
    var out = Record()
    out.event_id = "sel:1"
    out.time_unix = NOW - 60
    out.boot_id = "b1"
    out.component = "memory"
    out.subject = "DIMM D1"
    out.severity = "critical"
    out.state = "event"
    out.source = "sel"
    out.code = "memory_uncorrectable"
    out.message = "Uncorrectable ECC error on DIMM D1"
    return out^


def _acknowledgement() -> Record:
    """An operator's acknowledgement of `sel:1` for any boot, as `Alerts.Acknowledge` writes it."""
    var out = Record()
    out.event_id = "note:1"
    out.time_unix = NOW + 90
    out.component = "memory"
    out.severity = "info"
    out.state = "event"
    out.source = "operator"
    out.code = "note"
    out.message = "a spare is ordered"
    out.raw = "acknowledge hardware_fault critical - memory_uncorrectable/DIMM D1"
    out.about = "sel:1"
    out.by = "operator"
    return out^


def _records(*items: Record) -> List[Record]:
    var out = List[Record]()
    for item in items:
        out.append(item.copy())
    return out^


# Proves: the list answers a host's fault with its kind, the severity of its record, the host, the finding (the record's code and
# subject), the ids of its records, its message and the time the host was last heard (its last heartbeat, not the time of the
# listing); an acknowledgement flags it without removing it; an alert of a host never heard (a nearly full filesystem of a host that
# sent health once) is last seen at the listing and answers no records.
# Catches: a fault listed at the kind's severity, a finding or events left out of the answer, a last-heard time that moves with the
# listing, and an acknowledgement that hides the alert.
def test_the_list_answers_the_finding_the_records_the_severity_and_when_the_host_was_heard() raises:
    var world = World()
    world.hear("d1", 2_000)
    world.write("d1", _records(_ecc()))

    world.unix(NOW + 100)
    var alerts = world.listed(2_100, NOW + 100)
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].kind.number(), AlertKind.ALERT_KIND_HARDWARE_FAULT)
    assert_equal(alerts[0].severity.number(), AlertSeverity.ALERT_SEVERITY_CRITICAL)
    assert_equal(alerts[0].host_id, "d1")
    assert_equal(alerts[0].message, "d1: Uncorrectable ECC error on DIMM D1")
    assert_equal(alerts[0].first_observed_unix, NOW + 100)
    assert_equal(alerts[0].last_seen_unix, NOW)
    assert_equal(alerts[0].events, ["sel:1"])
    assert_equal(alerts[0].finding, "memory_uncorrectable/DIMM D1")
    assert_false(alerts[0].acknowledged)

    world.write("d1", _records(_acknowledgement()))
    var full = health_in("b9")
    full.filesystems.append(filesystem("/var", 2))
    world.reports.note(host("d9"), full^)
    world.unix(NOW + 400)
    var later = world.listed(2_400, NOW + 400)
    assert_equal(len(later), 2)
    assert_equal(later[0].kind.number(), AlertKind.ALERT_KIND_HARDWARE_FAULT)
    assert_equal(later[0].host_id, "d1")
    assert_true(later[0].acknowledged)
    assert_equal(later[0].last_seen_unix, NOW + 0)
    assert_equal(later[0].first_observed_unix, NOW + 400)
    assert_equal(later[0].severity.number(), AlertSeverity.ALERT_SEVERITY_CRITICAL)
    assert_equal(later[1].kind.number(), AlertKind.ALERT_KIND_STORAGE_FAILING)
    assert_equal(later[1].host_id, "d9")
    assert_equal(later[1].last_seen_unix, NOW + 400)
    assert_equal(later[1].severity.number(), AlertSeverity.ALERT_SEVERITY_CRITICAL)
    assert_equal(later[1].finding, "filesystem_full//var")
    assert_equal(len(later[1].events), 0)


# Proves: the facts the coordinator reads of the hosts it has heard are each host's whole log, newest first, and the last health of
# every host that sent one (a host that is not heard included), with `read` true; a log that cannot be read is left out, logged, and
# makes `read` false for the observation, and the alerts of the other hosts are still derived.
# Catches: a log read for the wrong host, a last health dropped, and a failed read taken for an empty log (the journal would end every
# alert of the host).
def test_the_facts_hold_each_heard_hosts_log_and_say_when_a_log_was_not_read() raises:
    var world = World()
    world.write("d1", _records(_ecc()))
    var health = health_in("b1")
    world.reports.note(host("d1"), health.copy())
    world.reports.note(host("d9"), health.copy())
    var facts = world.facts(["d1", "d2"])
    assert_true(facts.read)
    assert_equal(facts.records.hosts(), ["d1", "d2"])
    var in_the_log = _ecc()
    in_the_log.host_id = "d1"
    in_the_log.observed_unix = NOW
    assert_equal(facts.records.get("d1").value(), one_record(in_the_log^))
    assert_equal(len(facts.records.get("d2").value()), 0)
    assert_equal(facts.last.hosts(), ["d1", "d9"])
    assert_equal(facts.last.get("d9").value().boot_id, "b1")

    world.log.fail_reads(True)
    var unread = world.facts(["d1"])
    assert_false(unread.read)
    assert_equal(len(unread.records), 0)
    assert_equal(len(unread.last), 2)


# Proves: an alert that names a host the fleet has heard is last seen at that host's last heartbeat (the unix time of the observation
# less the silence), and any other alert (one that names no host, a name that is no host id, a host never heard) at the time of the
# observation.
# Catches: a last-seen time that is the observation's for a silent host, and one invented for an alert that is about no host.
def test_an_alert_is_last_seen_when_its_host_was_last_heard_else_at_the_observation() raises:
    var fleet = Fleet(0, QUIET_START)
    fleet.note_node(HostId.parse("d1"), Node("daemon", Platform.LINUX_X86_64, 2_000))
    var alerts = List[Alert]()
    var names = ["d1", "d9", "", "Not A Host"]
    for i in range(len(names)):
        alerts.append(Alert(Subject.of(Kind.SILENT_HOST, host=names[i]), String(), Said()))
    stamp_last_seen(alerts, fleet, At(2_250, NOW + 250))
    assert_equal(alerts[0].said.last_seen_unix, NOW)
    assert_equal(alerts[1].said.last_seen_unix, NOW + 250)
    assert_equal(alerts[2].said.last_seen_unix, NOW + 250)
    assert_equal(alerts[3].said.last_seen_unix, NOW + 250)


# Proves: a host heard later than the observation (a clock that moved back) is last seen at the observation, not before the start.
# Catches: a last-seen time that wraps below zero when the silence is negative.
def test_a_host_heard_after_the_observation_is_last_seen_at_the_observation() raises:
    var fleet = Fleet(0, QUIET_START)
    fleet.note_node(HostId.parse("d1"), Node("daemon", Platform.LINUX_X86_64, 3_000))
    var alerts = List[Alert]()
    alerts.append(Alert(Subject.of(Kind.SILENT_HOST, host="d1"), String(), Said()))
    stamp_last_seen(alerts, fleet, At(2_000, NOW))
    assert_equal(alerts[0].said.last_seen_unix, NOW)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
