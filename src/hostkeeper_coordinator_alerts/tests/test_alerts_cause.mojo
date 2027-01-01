# =============================================================================
# test_alerts_cause.mojo -- the likely cause of a service alert (cause.mojo): the incident's crash-looping job agent names the DIMM the
# host lost, the memory alert names the service alerts it caused, and nothing is linked across hosts, across boots, from a warning or a
# full disk, or outside the window.
# =============================================================================
#
# Ports the five tests of crates/hostkeeper-coordinator/src/alerts_cause_tests.rs: `a_crash_loop_on_a_host_short_of_memory_names_the_lost_dimm`,
# `a_crash_loop_with_no_hardware_alert_names_no_cause`, `a_record_of_the_boot_before_is_a_cause_within_the_window`,
# `nothing_is_linked_across_hosts_boots_or_from_a_warning_or_a_disk` and `an_alert_of_a_group_names_no_cause`. Every one is ported.
#
# Not ported: `grpc/tests/host_health.rs::the_incidents_crash_loop_names_the_short_memory_as_its_likely_cause`, which drives a heartbeat
# through the transport (step H11's): the same incident is `a_crash_loop_on_a_host_short_of_memory_names_the_lost_dimm`.
#
# Differences: the Rust reaches the derivation through the whole `derive`; these run the log's, the services' and the cause's, in that
# order, with the alerts sorted by subject between (`derived_over`, testing_alerts.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_coordinator_groups.service_health import ServiceSaid, Services

from hostkeeper_proto.agent import Health
from hostkeeper_proto.host_health import Baseline, FilesystemUse, HardwareEvent, HostHealth, ServiceRestarts, SourceState

from hostkeeper_coordinator_alerts.alerts import Alert
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.host_map import HostMap
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts
from hostkeeper_coordinator_alerts.testing_alerts import UNIX, derived_over, newest_first

comptime BOOTED: UInt64 = UNIX - 900
"""When the boot the hosts are in began: 15 minutes before the observation."""

comptime SHORT = "capacity_regressed: d1: Memory 16 GiB short: MemTotal 251543660 kB, was 268320876 kB; DIMM D1 empty"
"""The cause the incident's memory record is, as an effect names it."""


def _short(name: String, boot: String) -> Record:
    """The incident's capacity record of `name`: memory 16 GiB short since the boot `boot`, DIMM D1 empty, written by the
    coordinator's baseline after the boot."""
    var out = Record()
    out.host_id = name.copy()
    out.event_id = "baseline:" + name + ":" + boot + ":memory"
    out.time_unix = BOOTED + 180
    out.observed_unix = BOOTED + 180
    out.boot_id = boot.copy()
    out.component = "memory"
    out.subject = "DIMM D1"
    out.severity = "warning"
    out.state = "asserted"
    out.source = "baseline"
    out.code = "capacity_short"
    out.message = "Memory 16 GiB short: MemTotal 251543660 kB, was 268320876 kB; DIMM D1 empty"
    return out^


def _ecc(name: String, time: UInt64, severity: String) -> Record:
    """The incident's BMC record of `name`: an uncorrectable ECC error on DIMM D1 at `time`, read in the boot `b2` about the boot
    before."""
    var out = Record()
    out.host_id = name.copy()
    out.event_id = "sel:01a4@" + String(time)
    out.time_unix = time
    out.observed_unix = BOOTED + 300
    out.boot_id = "b2"
    out.of_previous_boot = True
    out.component = "memory"
    out.subject = "DIMM D1"
    out.severity = severity.copy()
    out.state = "event"
    out.source = "sel"
    out.code = "memory_uncorrectable"
    out.message = "Uncorrectable ECC error on DIMM D1"
    return out^


def _disk(name: String) -> Record:
    """A failing disk of `name`, critical, read in the boot `b2`."""
    var out = _short(name, "b2")
    out.event_id = "smart:nvme1n1"
    out.component = "disk"
    out.subject = "nvme1n1"
    out.severity = "critical"
    out.source = "smart"
    out.code = "disk_failing"
    out.message = "nvme1n1 failing"
    out.state = "asserted"
    return out^


def _looping() -> ServiceSaid:
    """The job agent of the incident: unhealthy for 20 minutes with `503 not placeable`, its units restarted 89 times, 7 of them in
    the last 10 minutes."""
    return ServiceSaid(
        Health.HEALTH_UNHEALTHY,
        Optional[String]("health_url_status"),
        Optional[String]("503 not placeable: memory short"),
        Optional[ServiceRestarts](ServiceRestarts(89, 7, "exit-code", Optional[Int32](1))),
        False,
    )


def _facts(names: List[String], records: List[Record]) raises -> HealthFacts:
    """The facts of hosts `names`, each in the boot `b2` that began at `BOOTED`, each running the job agent of `_looping` unhealthy
    for 20 minutes, `records` their logs."""
    var out = HealthFacts()
    out.read = True
    for i in range(len(names)):
        var mine = List[Record]()
        for j in range(len(records)):
            if records[j].host_id == names[i]:
                mine.append(records[j].copy())
        out.records.put(names[i], newest_first(mine))
        out.last.put(
            names[i],
            HostHealth(
                List[HardwareEvent](),
                Optional[Baseline](),
                "b2",
                BOOTED,
                False,
                List[SourceState](),
                List[FilesystemUse](),
            ),
        )
        var services = Services()
        _ = services.insert("js-agent", _looping())
        _ = out.services.insert(names[i], services^)
        var since = OrderedMap[UInt64]()
        _ = since.insert("js-agent", UNIX - 1_200)
        _ = out.unhealthy_since.insert(names[i], since^)
    return out^


def _derived(facts: HealthFacts) raises -> List[Alert]:
    return derived_over(OpsState(), facts)


def _causes(alerts: List[Alert]) -> List[String]:
    """Each alert's kind, host and likely cause, `kind host cause`."""
    var out = List[String]()
    for i in range(len(alerts)):
        out.append(
            alerts[i].subject.kind.log_token() + " " + alerts[i].subject.host + " " + alerts[i].said.likely_cause
        )
    return out^


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _records(*items: Record) -> List[Record]:
    var out = List[Record]()
    for item in items:
        out.append(item.copy())
    return out^


def _linked_kinds(facts: HealthFacts) raises -> List[String]:
    """The kinds of the alerts that name a likely cause."""
    var alerts = _derived(facts)
    var out = List[String]()
    for i in range(len(alerts)):
        if alerts[i].said.likely_cause != "":
            out.append(alerts[i].subject.kind.log_token())
    return out^


# Proves: the incident's crash-looping and unhealthy job agent, on a host whose memory came up short of its baseline in the boot it is
# in, each name that alert, and so the lost DIMM, as their likely cause, though the short memory was found after the service went bad;
# and the memory alert names both as what it is the likely cause of.
# Catches: a service alert of the incident that names no cause, so the operator chases the job agent instead of the DIMM, and a join
# that needs the cause to come first.
def test_a_crash_loop_on_a_host_short_of_memory_names_the_lost_dimm() raises:
    var alerts = _derived(_facts(_names("d1"), _records(_short("d1", "b2"))))
    assert_equal(
        _causes(alerts),
        [
            "capacity_regressed d1 likely cause of service_unhealthy of js-agent, service_crash_loop of js-agent",
            "service_unhealthy d1 " + String(SHORT),
            "service_crash_loop d1 " + String(SHORT),
        ],
    )


# Proves: the same crash loop on a host whose log holds no hardware alert names no cause, and raises nothing else.
# Catches: a cause invented for every service alert, which would send an operator to look at sound hardware.
def test_a_crash_loop_with_no_hardware_alert_names_no_cause() raises:
    var alerts = _derived(_facts(_names("d1"), List[Record]()))
    assert_equal(_causes(alerts), ["service_unhealthy d1 ", "service_crash_loop d1 "])


# Proves: a critical BMC record of the boot before is a cause when it happened at most `--alert-cause-window-secs` (600 s) before the
# boot, and not one second earlier; with both it and the short memory, an effect names both, the fault first.
# Catches: an old fault the BMC still lists, read at boot, blamed for today's crash loop, and a window compared with `>`.
def test_a_record_of_the_boot_before_is_a_cause_within_the_window() raises:
    var both = _derived(_facts(_names("d1"), _records(_ecc("d1", BOOTED - 600, "critical"), _short("d1", "b2"))))
    var loops = List[String]()
    for i in range(len(both)):
        if both[i].subject.kind == Kind.SERVICE_CRASH_LOOP:
            loops.append(both[i].said.likely_cause.copy())
    assert_equal(loops, ["hardware_fault: d1: Uncorrectable ECC error on DIMM D1; " + String(SHORT)])
    var early = _derived(_facts(_names("d1"), _records(_ecc("d1", BOOTED - 601, "critical"))))
    assert_equal(
        _causes(early), ["hardware_fault d1 ", "service_unhealthy d1 ", "service_crash_loop d1 "]
    )


# Proves: no link from a `hardware_fault` that is a warning, a critical `storage_failing`, a short memory of another boot than the
# host's now, another host's short memory, or to a host whose last health named no boot.
# Catches: a link of no time or place, where a wrong link is worse than none: a corrected-error warning or a full disk blamed for a
# crash loop, yesterday's boot blamed for today's, and one host's fault pinned on another's service.
def test_nothing_is_linked_across_hosts_boots_or_from_a_warning_or_a_disk() raises:
    assert_equal(len(_linked_kinds(_facts(_names("d1"), _records(_ecc("d1", BOOTED - 60, "warning"))))), 0)
    assert_equal(len(_linked_kinds(_facts(_names("d1"), _records(_disk("d1"))))), 0)
    assert_equal(len(_linked_kinds(_facts(_names("d1"), _records(_short("d1", "b1"))))), 0)
    assert_equal(
        _linked_kinds(_facts(_names("d1", "d2"), _records(_short("d2", "b2")))),
        ["capacity_regressed", "service_unhealthy", "service_crash_loop"],
    )
    var d2_only = _derived(_facts(_names("d1", "d2"), _records(_short("d2", "b2"))))
    for i in range(len(d2_only)):
        if d2_only[i].subject.host == "d1":
            assert_equal(d2_only[i].said.likely_cause, "")
    var no_boot = _facts(_names("d1"), _records(_short("d1", "b2")))
    no_boot.last = HostMap[HostHealth]()
    assert_equal(len(_linked_kinds(no_boot)), 0)


# Proves: an outage of a group (one alert that names no host) gets no likely cause, though a host of it is short of memory.
# Catches: one host's DIMM named as the cause of a group's lease-server outage.
def test_an_alert_of_a_group_names_no_cause() raises:
    var facts = _facts(_names("d1", "d2", "d3"), _records(_short("d1", "b2")))
    var names = _names("d1", "d2", "d3")
    for i in range(len(names)):
        var held = facts.services.get(names[i])
        var services = held.take()
        var heard = services.get("js-agent")
        var word = heard.take()
        word.restarts = Optional[ServiceRestarts]()
        _ = services.insert("js-agent", word^)
        _ = facts.services.insert(names[i], services^)
    var alerts = _derived(facts)
    var seen = False
    for i in range(len(alerts)):
        if alerts[i].subject.kind == Kind.SERVICE_UNHEALTHY:
            assert_equal(alerts[i].subject.host, "")
            assert_equal(alerts[i].said.likely_cause, "")
            seen = True
        assert_equal(alerts[i].said.likely_cause, "")
    assert_true(seen)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
