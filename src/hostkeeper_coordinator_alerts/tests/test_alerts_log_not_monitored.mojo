# =============================================================================
# test_alerts_log_not_monitored.mojo -- `host_not_monitored` over a coordinator: what the list answers of a source the host is expected
# to have and cannot read, and the BMC's event log while `bmc_missing` stands (log_alerts.mojo).
# =============================================================================
#
# Ports the two tests of crates/hostkeeper-coordinator/src/alerts_log_not_monitored_tests.rs:
# `a_source_not_monitored_is_listed_acknowledged_and_ended_once_read` and `the_bmcs_event_log_is_not_raised_while_bmc_missing_stands`.
# Every one is ported.
#
# Differences: the Rust acknowledges through `Alerts.Acknowledge` (alerts_notes.rs, ported in test_alerts_notes.mojo); here the note that call writes is
# written to the log as the operator's (`_ack`: its `raw` is `acknowledge <kind> <severity> <boot or -> <finding>`, about no record).
# The listing is `World.listed` (testing_world.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import Baseline, FilesystemUse, HardwareEvent, HostHealth, SourceState, SourceStatus
from hostkeeper_proto.operator import Alert as ProtoAlert
from hostkeeper_proto.operator import AlertKind

from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.testing_alerts import host
from hostkeeper_coordinator_alerts.testing_world import NOW, World


struct _Source(Copyable, Movable):
    var name: String
    var status: Int

    def __init__(out self, name: String, status: Int):
        self.name = name.copy()
        self.status = status


def _health(boot: String, sources: List[_Source], why: String) -> HostHealth:
    """A health of the boot `boot` whose sources are `sources`, the reason `why` for each that is not read."""
    var states = List[SourceState]()
    for i in range(len(sources)):
        var reason = String() if sources[i].status == SourceStatus.SOURCE_STATUS_OK else why.copy()
        states.append(SourceState(sources[i].name.copy(), SourceStatus(sources[i].status), reason^))
    return HostHealth(
        List[HardwareEvent](), Optional[Baseline](), boot.copy(), 0, False, states^, List[FilesystemUse]()
    )


def _kinds(world: World) raises -> List[String]:
    """The kind, finding and acknowledgement of each alert the list answers now, `number finding acknowledged`."""
    var out = List[String]()
    var listed = world.listed(2_010, NOW + 10)
    for i in range(len(listed)):
        out.append(String(listed[i].kind.number()) + " " + listed[i].finding + " " + String(listed[i].acknowledged))
    return out^


def _heard() raises -> World:
    """A coordinator that heard `d1`'s heartbeat, at `NOW`, and reads `NOW` + 10 s."""
    var world = World()
    world.hear("d1", 2_000)
    world.unix(NOW + 10)
    return world^


def _ack(kind: String, severity: String, boot: String, finding: String) -> Record:
    """The note `Alerts.Acknowledge` writes of the alert of `kind`, `severity` and `finding` of `d1` in the boot `boot`."""
    var out = Record()
    out.event_id = "note:" + finding
    out.time_unix = NOW + 5
    out.component = "host"
    out.severity = "info"
    out.state = "event"
    out.source = "operator"
    out.code = "note"
    out.message = "config package on its way"
    out.raw = "acknowledge " + kind + " " + severity + " " + boot + " " + finding
    out.by = "operator"
    return out^


def _one(record: Record) -> List[Record]:
    var out = List[Record]()
    out.append(record.copy())
    return out^


def _sources(*pairs: _Source) -> List[_Source]:
    var out = List[_Source]()
    for pair in pairs:
        out.append(pair.copy())
    return out^


comptime _OK = SourceStatus.SOURCE_STATUS_OK
comptime _UNSUPPORTED = SourceStatus.SOURCE_STATUS_UNSUPPORTED
comptime _UNREADABLE = SourceStatus.SOURCE_STATUS_UNREADABLE
comptime _NOT_MONITORED = AlertKind.ALERT_KIND_HOST_NOT_MONITORED


# Proves: a host whose rasdaemon is not installed is listed with one `host_not_monitored` warning, finding
# `not_monitored/rasdaemon`, the daemon's reason in its message and no record; an operator acknowledges it by that finding; a heartbeat
# that leaves its sources out keeps it, acknowledged; a new boot that still lacks rasdaemon brings it back unacknowledged; and the first
# health that reports rasdaemon read ends it.
# Catches: the kind not derived (the fleet never told which hosts lack the tools), an alert that cannot be acknowledged, one ended by a
# heartbeat over its bound (raised again at the next), an acknowledgement that outlives a reboot, and one that stays once the tools are
# installed.
def test_a_source_not_monitored_is_listed_acknowledged_and_ended_once_read() raises:
    var world = _heard()
    var lacking = _sources(_Source("smart", _OK), _Source("rasdaemon", _UNSUPPORTED), _Source("hwmon", _OK))
    world.reports.note(host("d1"), _health("b1", lacking, "no rasdaemon database"))
    var alerts = world.listed(2_010, NOW + 10)
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].kind.number(), _NOT_MONITORED)
    assert_equal(alerts[0].severity.number(), 2)
    assert_equal(alerts[0].host_id, "d1")
    assert_equal(alerts[0].message, "d1: rasdaemon is not monitored, unsupported: no rasdaemon database")
    assert_equal(alerts[0].last_seen_unix, NOW)
    assert_equal(alerts[0].finding, "not_monitored/rasdaemon")
    assert_equal(len(alerts[0].events), 0)
    assert_false(alerts[0].acknowledged)

    world.write("d1", _one(_ack("host_not_monitored", "warning", "b1", "not_monitored/rasdaemon")))
    var open = String(_NOT_MONITORED) + " not_monitored/rasdaemon True"
    assert_equal(_kinds(world), [open])

    world.reports.note(host("d1"), _health("b1", List[_Source](), ""))
    assert_equal(_kinds(world), [open])

    world.reports.note(host("d1"), _health("b2", lacking, "no rasdaemon database"))
    assert_equal(_kinds(world), [String(_NOT_MONITORED) + " not_monitored/rasdaemon False"])

    world.reports.note(host("d1"), _health("b2", _sources(_Source("rasdaemon", _OK), _Source("smart", _OK)), ""))
    assert_equal(len(_kinds(world)), 0)


def _bmc(id: String, state: String, about: String) -> Record:
    """A `bmc_missing` record of `d1`, `state` (`asserted`, or `deasserted` about the assertion)."""
    var out = Record()
    out.event_id = id.copy()
    out.time_unix = NOW - 60
    out.boot_id = "b1"
    out.component = "host"
    out.subject = "BMC"
    out.severity = "warning" if state == "asserted" else "info"
    out.state = state.copy()
    out.source = "sel"
    out.code = "bmc_missing"
    out.message = "no BMC answers"
    out.about = about.copy()
    return out^


# Proves: while a `bmc_missing` record of the host stands, its BMC's event log not read is that alert alone, and its other sources not
# read are still raised; once the record is deasserted, the event log not read is `host_not_monitored` of `sel`.
# Catches: one missing BMC told twice, and the BMC's event log never raised once `bmc_missing` has ended (a daemon that may not open the
# device).
def test_the_bmcs_event_log_is_not_raised_while_bmc_missing_stands() raises:
    var world = _heard()
    world.write("d1", _one(_bmc("sel:bmc", "asserted", "")))
    world.reports.note(
        host("d1"), _health("b1", _sources(_Source("sel", _UNSUPPORTED), _Source("journal", _UNREADABLE)), "gone")
    )
    var missing = String(AlertKind.ALERT_KIND_BMC_MISSING) + " bmc_missing/BMC False"
    assert_equal(_kinds(world), [String(_NOT_MONITORED) + " not_monitored/journal False", missing])

    world.write("d1", _one(_bmc("sel:bmc:end", "deasserted", "sel:bmc")))
    assert_equal(
        _kinds(world),
        [
            String(_NOT_MONITORED) + " not_monitored/journal False",
            String(_NOT_MONITORED) + " not_monitored/sel False",
        ],
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
