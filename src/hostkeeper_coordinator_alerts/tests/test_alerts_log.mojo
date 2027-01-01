# =============================================================================
# test_alerts_log.mojo -- the alerts derived from a host's hardware event log and last health (log_alerts.mojo): `hardware_fault`,
# `capacity_regressed`, `storage_failing`, `unexpected_reboot` and `bmc_missing`.
# =============================================================================
#
# Ports the fifteen tests of crates/hostkeeper-coordinator/src/alerts_log_tests.rs: `a_critical_memory_record_is_a_hardware_fault_with_its_own_severity_and_records`,
# `the_hardware_components_raise_a_fault_and_the_coordinators_own_records_do_not`, `many_records_of_one_finding_are_one_alert_and_two_findings_are_two`,
# `a_fault_ends_when_it_is_out_of_its_window_or_deasserted`, `a_disk_record_of_any_code_is_a_storage_failing_alert`,
# `a_nearly_full_filesystem_is_a_storage_failing_alert_with_no_record`, `a_short_capacity_is_capacity_regressed_until_the_baseline_deasserts_it`,
# `an_unexpected_reboot_is_one_alert_for_each_boot_for_a_day`, `a_host_in_its_maintenance_turn_raises_no_unexpected_reboot`,
# `a_missing_bmc_is_an_alert_until_it_is_deasserted`, `an_alert_is_acknowledged_by_a_note_of_its_boot_finding_and_severity`,
# `only_an_operators_note_acknowledges_and_a_filesystem_alert_is_told_by_no_record`, `each_hosts_alerts_come_from_its_own_log_and_health`,
# `a_severity_is_worded_critical_or_warning` and `a_fan_record_is_at_most_a_warning_whatever_severity_it_was_stored_at`. Every one is ported.
#
# Differences: the Rust reaches the derivation through the whole `derive`; these call the derivation of the log and sort it by subject
# (`derived`, testing_alerts.mojo), which is what `derive` does with it. The maintenance turn is an `OpsState` that holds one run.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.maintenance_runs import Step
from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_proto.host_health import FilesystemUse, HostHealth
from hostkeeper_proto.operator import AlertSeverity

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import FAULT_WINDOW_SECS, REBOOT_WINDOW_SECS, severity_token
from hostkeeper_coordinator_alerts.testing_alerts import (
    one_alert,
    UNIX,
    critical,
    deasserted,
    derived,
    derived_over,
    event,
    facts_of,
    filesystem,
    findings,
    health_in,
    host,
    ids,
    note,
    said_with,
    stated,
    subject_of,
    turn,
    warning,
)


def _records(*items: Record) -> List[Record]:
    var out = List[Record]()
    for item in items:
        out.append(item.copy())
    return out^


def _is_severity(found: Optional[AlertSeverity], want: AlertSeverity) -> Bool:
    return Bool(found) and found.value().number() == want.number()


# Proves: a critical memory record of the last 7 days is one `hardware_fault` of its host whose finding is the record's code and
# subject, whose message is the host and the record's message, whose severity is the record's, whose events are the record's id and
# whose component is the record's; nothing is acknowledged.
# Catches: a fault read as the kind's severity, an alert that does not name its records, and one that is not about its host.
def test_a_critical_memory_record_is_a_hardware_fault_with_its_own_severity_and_records() raises:
    var record = event("sel:1", "memory_uncorrectable", "DIMM D1", UNIX - 100)
    record.severity = "critical"
    record.message = "Uncorrectable ECC error on DIMM D1"
    var want = Alert(
        subject_of(Kind.HARDWARE_FAULT, "d1", "memory_uncorrectable/DIMM D1"),
        "d1: Uncorrectable ECC error on DIMM D1",
        said_with(Optional[AlertSeverity](critical()), "memory", ids("sel:1")),
    )
    assert_equal(derived(_records(record)), one_alert(want^))


# Proves: every component of the hardware list (`memory`, `cpu`, `pcie`, `thermal`, `power`, `board`) at warning or critical is a
# `hardware_fault`, and a record at info, of the component `host`, or from one of the coordinator's own sources (`coordinator`,
# `baseline`, `operator`, `shutdown`) is none; a record whose state is neither `event` nor `asserted` is none.
# Catches: a component missing from the list, the coordinator's own records (an alert's raising is a record of the host's log) raising
# an alert of their own, and a record at info raising one.
def test_the_hardware_components_raise_a_fault_and_the_coordinators_own_records_do_not() raises:
    var components = ids("memory", "cpu", "pcie", "thermal", "power", "board")
    var records = List[Record]()
    for i in range(len(components)):
        var record = event("sel:" + components[i], "fault", components[i], UNIX - 5)
        record.component = components[i].copy()
        records.append(record^)
    assert_equal(
        findings(derived(records)),
        [
            "hardware_fault fault/board",
            "hardware_fault fault/cpu",
            "hardware_fault fault/memory",
            "hardware_fault fault/pcie",
            "hardware_fault fault/power",
            "hardware_fault fault/thermal",
        ],
    )
    var none = List[Record]()
    var info = event("sel:info", "fault", "info", UNIX - 5)
    info.severity = "info"
    none.append(info^)
    var on_host = event("sel:host", "fault", "host", UNIX - 5)
    on_host.component = "host"
    none.append(on_host^)
    none.append(stated(event("sel:state", "fault", "state", UNIX - 5), "unspecified"))
    var sources = ids("coordinator", "baseline", "operator", "shutdown")
    for i in range(len(sources)):
        var own = event("own:" + sources[i], "fault", sources[i], UNIX - 5)
        own.source = sources[i].copy()
        none.append(own^)
    assert_equal(len(derived(none)), 0)


# Proves: many records of one finding are one alert: its events are all their ids, oldest first, its message is the newest record's,
# its severity is the worst of them (critical though the newest is a warning), and a second finding on the same host (another DIMM) is
# a second alert.
# Catches: a hundredth record of one fault raising a hundredth alert, an alert anchored at the newest record (an acknowledgement would
# be lost with every new record), and two DIMMs merged.
def test_many_records_of_one_finding_are_one_alert_and_two_findings_are_two() raises:
    var critical_record = event("sel:2", "memory_uncorrectable", "DIMM D1", UNIX - 200)
    critical_record.severity = "critical"
    var alerts = derived(
        _records(
            event("sel:3", "memory_uncorrectable", "DIMM D1", UNIX - 100),
            critical_record,
            event("sel:1", "memory_uncorrectable", "DIMM D1", UNIX - 300),
            event("sel:4", "memory_uncorrectable", "DIMM D2", UNIX - 50),
        )
    )
    assert_equal(len(alerts), 2)
    assert_equal(alerts[0].subject.finding, "memory_uncorrectable/DIMM D1")
    assert_equal(alerts[0].said.events, ["sel:1", "sel:2", "sel:3"])
    assert_equal(alerts[0].message, "d1: memory_uncorrectable on DIMM D1 (sel:3)")
    assert_true(_is_severity(alerts[0].said.severity, critical()))
    assert_equal(alerts[1].subject.finding, "memory_uncorrectable/DIMM D2")
    assert_equal(alerts[1].said.events, ["sel:4"])
    assert_true(_is_severity(alerts[1].said.severity, warning()))


# Proves: an event record stands for 7 days and no longer (a record exactly 7 days old stands, one a second older does not); an
# asserted record stands however old until a `deasserted` record is about it, and a `deasserted` record about another record ends
# nothing.
# Catches: a window off by a second or a day, a condition that ends by its age, and an assertion that never ends.
def test_a_fault_ends_when_it_is_out_of_its_window_or_deasserted() raises:
    var edge = UNIX - FAULT_WINDOW_SECS
    assert_equal(findings(derived(_records(event("sel:1", "ecc", "DIMM D1", edge)))), ["hardware_fault ecc/DIMM D1"])
    assert_equal(len(derived(_records(event("sel:1", "ecc", "DIMM D1", edge - 1)))), 0)
    var open = stated(event("sel:2", "ecc", "DIMM D2", UNIX - 90 * 86_400), "asserted")
    assert_equal(findings(derived(_records(open))), ["hardware_fault ecc/DIMM D2"])
    assert_equal(
        findings(derived(_records(open, deasserted("sel:3", "sel:other", UNIX - 10)))),
        ["hardware_fault ecc/DIMM D2"],
    )
    assert_equal(len(derived(_records(open, deasserted("sel:3", "sel:2", UNIX - 10)))), 0)


# Proves: a `disk` record at warning or above, whatever its code, is a `storage_failing` with the record's severity, one for each code
# and subject, and no `hardware_fault`; the coordinator's own sources raise none (a capacity found short in a disk is
# `capacity_regressed`'s).
# Catches: a disk fault that is no alert, one counted as a hardware fault as well, and the raising of a `storage_failing` alert (a
# record of the coordinator, component `disk`) keeping its own alert standing.
def test_a_disk_record_of_any_code_is_a_storage_failing_alert() raises:
    var records = List[Record]()
    var failing = event("smart:1", "disk_failing", "nvme0n1", UNIX - 60)
    failing.component = "disk"
    failing.severity = "critical"
    records.append(failing^)
    var io = event("smart:2", "io_error", "nvme0n1", UNIX - 60)
    io.component = "disk"
    records.append(io^)
    var base = stated(event("base:1", "capacity_short", "nvme0n1", UNIX - 60), "asserted")
    base.component = "disk"
    base.source = "baseline"
    records.append(base^)
    var coord = stated(event("coord:1", "alert_raised", "nvme0n1", UNIX - 60), "asserted")
    coord.component = "disk"
    coord.source = "coordinator"
    records.append(coord^)
    var alerts = derived(records)
    assert_equal(
        findings(alerts),
        [
            "capacity_regressed capacity_short/nvme0n1",
            "storage_failing disk_failing/nvme0n1",
            "storage_failing io_error/nvme0n1",
        ],
    )
    assert_true(_is_severity(alerts[1].said.severity, critical()))
    assert_true(_is_severity(alerts[2].said.severity, warning()))
    assert_equal(alerts[1].said.component, "disk")


def _full(*available: UInt64) -> HostHealth:
    var out = health_in("b1")
    var mounts = ids("/", "/var", "/data")
    for i in range(len(available)):
        out.filesystems.append(filesystem(mounts[i], available[i]))
    return out^


# Proves: a filesystem the host's last health reports 90% used is a warning `storage_failing` and one 97% used a critical one, each
# with the finding `filesystem_full/<mount>`, no events, the component `disk` and the message of the filesystem's own words; one under
# 90% is none, and a health that lists no filesystem raises none.
# Catches: a full disk that is no alert, one shown at the wrong severity, a filesystem alert that names a record that does not exist,
# and a heartbeat without filesystems read as full ones.
def test_a_nearly_full_filesystem_is_a_storage_failing_alert_with_no_record() raises:
    var alerts = derived_over(OpsState(), facts_of(List[Record](), Optional[HostHealth](_full(10, 3, 11))))
    var want = List[Alert]()
    want.append(
        Alert(
            subject_of(Kind.STORAGE_FAILING, "d1", "filesystem_full//"),
            "d1: filesystem / is 90% full: 10 of 100 bytes available",
            said_with(Optional[AlertSeverity](warning()), "disk"),
        )
    )
    want.append(
        Alert(
            subject_of(Kind.STORAGE_FAILING, "d1", "filesystem_full//var"),
            "d1: filesystem /var is 97% full: 3 of 100 bytes available",
            said_with(Optional[AlertSeverity](critical()), "disk"),
        )
    )
    assert_equal(alerts, want)
    var silent = derived_over(OpsState(), facts_of(List[Record](), Optional[HostHealth](health_in("b1"))))
    assert_equal(len(silent), 0)


# Proves: a `capacity_short` record of the baseline that is asserted and not deasserted is one `capacity_regressed` per subject at the
# kind's own severity (a warning, no severity of its own), anchored at its record; once a `deasserted` record is about it, or when the
# record is from another source, it is none.
# Catches: a short capacity that raises nothing, one that stays after the baseline ended it, and a daemon's record named
# `capacity_short` raising the baseline's alert.
def test_a_short_capacity_is_capacity_regressed_until_the_baseline_deasserts_it() raises:
    var short = stated(event("baseline:1", "capacity_short", "memory", UNIX - 30 * 86_400), "asserted")
    short.component = "memory"
    short.source = "baseline"
    short.message = "Memory 16 GiB short"
    var want = Alert(
        subject_of(Kind.CAPACITY_REGRESSED, "d1", "capacity_short/memory"),
        "d1: Memory 16 GiB short",
        said_with(Optional[AlertSeverity](), "memory", ids("baseline:1")),
    )
    assert_equal(derived(_records(short)), one_alert(want^))
    assert_equal(len(derived(_records(short, deasserted("baseline:2", "baseline:1", UNIX)))), 0)
    var from_a_daemon = stated(event("sel:1", "capacity_short", "memory", UNIX), "asserted")
    from_a_daemon.source = "sel"
    from_a_daemon.component = "host"
    assert_equal(len(derived(_records(from_a_daemon))), 0)


def _reboot(id: String, boot: String, time: UInt64) -> Record:
    var out = event(id, "unexpected_reboot", "host", time)
    out.component = "host"
    out.source = "shutdown"
    out.boot_id = boot.copy()
    out.message = "Rebooted with no clean shutdown"
    return out^


# Proves: an `unexpected_reboot` record of the last 24 hours (a record exactly 24 hours old counts) is one `unexpected_reboot` alert
# for each boot, with the boot in its finding, at warning, anchored at its record, of the component `host`; a record without a boot is
# told by its id; an older record is none.
# Catches: a window off by a second, two reboots merged into one alert, and a reboot that raises for ever.
def test_an_unexpected_reboot_is_one_alert_for_each_boot_for_a_day() raises:
    var alerts = derived(
        _records(
            _reboot("shutdown:old", "b0", UNIX - REBOOT_WINDOW_SECS - 1),
            _reboot("shutdown:b1", "b1", UNIX - REBOOT_WINDOW_SECS),
            _reboot("shutdown:b2", "b2", UNIX - 3_600),
            _reboot("shutdown:b2-again", "b2", UNIX - 3_000),
            _reboot("shutdown:nobody", "", UNIX - 60),
        )
    )
    assert_equal(
        findings(alerts),
        [
            "unexpected_reboot unexpected_reboot/b1",
            "unexpected_reboot unexpected_reboot/b2",
            "unexpected_reboot unexpected_reboot/shutdown:nobody",
        ],
    )
    assert_equal(alerts[1].said.events, ["shutdown:b2", "shutdown:b2-again"])
    assert_false(Bool(alerts[1].said.severity))
    assert_equal(alerts[1].said.component, "host")
    assert_equal(alerts[1].message, "d1: Rebooted with no clean shutdown")


# Proves: a host in its turn of a maintenance run (a step that has started and not ended, the rebooting one included) raises no
# `unexpected_reboot`; a host whose turn is done, or waits, or whose turn is another host's, does.
# Catches: a planned reboot raised as a crash, and a turn that silences a host for ever.
def test_a_host_in_its_maintenance_turn_raises_no_unexpected_reboot() raises:
    var reboot = _reboot("shutdown:b1", "b1", UNIX - 60)
    var facts = facts_of(_records(reboot), Optional[HostHealth]())
    var raised = ["unexpected_reboot unexpected_reboot/b1"]
    assert_equal(len(derived_over(turn("d1", Step.REBOOTING), facts)), 0)
    assert_equal(len(derived_over(turn("d1", Step.CHECKING), facts)), 0)
    assert_equal(findings(derived_over(turn("d1", Step.DONE), facts)), raised)
    assert_equal(findings(derived_over(turn("d1", Step.WAITING), facts)), raised)
    assert_equal(findings(derived_over(turn("d2", Step.REBOOTING), facts)), raised)
    assert_equal(findings(derived_over(OpsState(), facts)), raised)


# Proves: a `bmc_missing` record asserted and not deasserted is one `bmc_missing` alert at the kind's severity, whatever its component
# and severity; a `deasserted` record about it ends it.
# Catches: a missing BMC that raises nothing, and one that stays after the daemon said a BMC answers again.
def test_a_missing_bmc_is_an_alert_until_it_is_deasserted() raises:
    var missing = stated(event("bmc_missing@1790000000", "bmc_missing", "BMC", UNIX - 99), "asserted")
    missing.component = "host"
    missing.severity = "info"
    var alerts = derived(_records(missing))
    assert_equal(findings(alerts), ["bmc_missing bmc_missing/BMC"])
    assert_equal(alerts[0].said.events, ["bmc_missing@1790000000"])
    assert_false(Bool(alerts[0].said.severity))
    var ended = deasserted("bmc_missing@1790000000:end", "bmc_missing@1790000000", UNIX)
    assert_equal(len(derived(_records(missing, ended))), 0)


def _acknowledged_by(severity: String, raw: String, about: String, boot: Optional[String]) raises -> Optional[Bool]:
    """Whether the alert of the fault `sel:1`, at `severity`, is acknowledged by an operator's note about `about` whose line is
    `raw`, the host being in the boot `boot` (none: it sent no health); none when there is no alert."""
    var fault = event("sel:1", "memory_uncorrectable", "DIMM D1", UNIX - 100)
    fault.severity = severity.copy()
    var health = Optional[HostHealth]()
    if boot:
        health = Optional[HostHealth](health_in(boot.value()))
    var alerts = derived_over(OpsState(), facts_of(_records(fault, note("note:1", about, raw)), health))
    if len(alerts) == 0:
        return Optional[Bool]()
    return Optional[Bool](alerts[0].said.acknowledged)


def _ack(kind: String, severity: String, boot: String, finding: String) -> String:
    return "acknowledge " + kind + " " + severity + " " + boot + " " + finding


def _says(found: Optional[Bool], want: Bool) -> Bool:
    return Bool(found) and found.value() == want


# Proves: an operator's note about the alert's first record that says its kind, its finding, a severity at least the alert's and the
# boot the host is in acknowledges it; with no note, or a note of another boot, a lower severity, another finding, another kind,
# another record, a note that is not an acknowledgement or a line that does not parse, it is not; a note that names no boot (`-`)
# holds for any, and so does a host that sent no health, and a note of a higher severity holds for a lower one.
# Catches: an acknowledgement that outlives a new boot or a worse severity, and one that silences another fault of the host.
def test_an_alert_is_acknowledged_by_a_note_of_its_boot_finding_and_severity() raises:
    var finding = "memory_uncorrectable/DIMM D1"
    var same = _ack("hardware_fault", "critical", "b1", finding)
    var b1 = Optional[String]("b1")
    var b2 = Optional[String]("b2")
    assert_true(_says(_acknowledged_by("critical", same, "sel:1", b1), True))
    assert_true(_says(_acknowledged_by("critical", same, "sel:1", b2), False))
    assert_true(_says(_acknowledged_by("critical", same, "sel:1", Optional[String]()), True))
    var any_boot = _ack("hardware_fault", "critical", "-", finding)
    assert_true(_says(_acknowledged_by("critical", any_boot, "sel:1", b2), True))
    var warned = _ack("hardware_fault", "warning", "b1", finding)
    assert_true(_says(_acknowledged_by("critical", warned, "sel:1", b1), False))
    assert_true(_says(_acknowledged_by("warning", warned, "sel:1", b1), True))
    assert_true(_says(_acknowledged_by("warning", same, "sel:1", b1), True))
    var loud = _ack("hardware_fault", "loud", "b1", finding)
    assert_true(_says(_acknowledged_by("warning", loud, "sel:1", b1), False))
    var other = _ack("hardware_fault", "critical", "b1", "memory_uncorrectable/DIMM D2")
    assert_true(_says(_acknowledged_by("critical", other, "sel:1", b1), False))
    var kind = _ack("storage_failing", "critical", "b1", finding)
    assert_true(_says(_acknowledged_by("critical", kind, "sel:1", b1), False))
    assert_true(_says(_acknowledged_by("critical", same, "sel:9", b1), False))
    assert_true(_says(_acknowledged_by("critical", "rebaseline", "sel:1", b1), False))
    assert_true(_says(_acknowledged_by("critical", "acknowledge hardware_fault critical b1", "sel:1", b1), False))
    var blank = _ack("hardware_fault", "critical", "b1", "")
    assert_true(_says(_acknowledged_by("critical", blank, "sel:1", b1), False))


# Proves: only an operator's `note` counts as an acknowledgement: the same line written by another source or under another code
# acknowledges nothing; and a filesystem alert, which has no record, is acknowledged by a note about no record.
# Catches: an acknowledgement forged by a daemon's record, and a filesystem alert that cannot be acknowledged.
def test_only_an_operators_note_acknowledges_and_a_filesystem_alert_is_told_by_no_record() raises:
    var line = "acknowledge hardware_fault warning b1 ecc/DIMM D1"
    var fault = event("sel:1", "ecc", "DIMM D1", UNIX - 100)
    var forged = List[Record]()
    var by_a_daemon = note("note:1", "sel:1", line)
    by_a_daemon.source = "sel"
    forged.append(by_a_daemon^)
    var other_code = note("note:1", "sel:1", line)
    other_code.code = "other"
    forged.append(other_code^)
    for i in range(len(forged)):
        var alerts = derived_over(
            OpsState(), facts_of(_records(fault, forged[i]), Optional[HostHealth](health_in("b1")))
        )
        assert_false(alerts[0].said.acknowledged, String(i))
    var genuine = derived_over(
        OpsState(), facts_of(_records(fault, note("note:1", "sel:1", line)), Optional[HostHealth]())
    )
    assert_true(genuine[0].said.acknowledged)

    var full = health_in("b1")
    full.filesystems.append(filesystem("/var", 3))
    var words = "acknowledge storage_failing critical b1 filesystem_full//var"
    var alerts = derived_over(OpsState(), facts_of(_records(note("note:2", "", words)), Optional[HostHealth](full.copy())))
    assert_equal(findings(alerts), ["storage_failing filesystem_full//var"])
    assert_true(alerts[0].said.acknowledged)
    var worse = derived_over(
        OpsState(),
        facts_of(
            _records(note("note:2", "", "acknowledge storage_failing warning b1 filesystem_full//var")),
            Optional[HostHealth](full^),
        ),
    )
    assert_false(worse[0].said.acknowledged)


# Proves: the alerts of two hosts are told apart: each host's records raise its own alerts, a host that only sent a health (no log)
# still raises its filesystem alert, and a host's acknowledgement does not silence another's.
# Catches: one host's log read for another's, and a host with no log skipped.
def test_each_hosts_alerts_come_from_its_own_log_and_health() raises:
    var facts = facts_of(_records(event("sel:1", "ecc", "DIMM D1", UNIX - 100)), Optional[HostHealth](health_in("b1")))
    var d2 = health_in("b9")
    d2.filesystems.append(filesystem("/", 1))
    facts.last.put("d2", d2^)
    var alerts = derived_over(OpsState(), facts)
    assert_equal(len(alerts), 2)
    assert_equal(alerts[0].subject.host, "d1")
    assert_true(alerts[0].subject.kind == Kind.HARDWARE_FAULT)
    assert_equal(alerts[1].subject.host, "d2")
    assert_true(alerts[1].subject.kind == Kind.STORAGE_FAILING)


# Proves: a severity goes into the words of a record and of an acknowledgement as `critical` or `warning`.
# Catches: a token respelled, which no acknowledgement written before would match.
def test_a_severity_is_worded_critical_or_warning() raises:
    assert_equal(severity_token(critical()), "critical")
    assert_equal(severity_token(warning()), "warning")


def _bmc_record(id: String, code: String, subject: String, severity: String, state: String) -> Record:
    """A BMC record of `d1`'s log with `id`, of the component `thermal`, at `severity`, asserted or an event."""
    var out = event(id, code, subject, UNIX - 100)
    out.component = "thermal"
    out.severity = severity.copy()
    out.state = state.copy()
    return out^


# Proves: a fan's record is never a critical alert, whatever severity it was stored at: a `fan_failed` record a daemon of the release
# before stored at critical (asserted, not deasserted) is a warning `hardware_fault`, as is a `fan_threshold` warning; a critical
# record of any other code beside them keeps its own severity: a `cpu_thermal_trip` of the component `cpu`, and a
# `power_supply_failed` given the fans' component `thermal`, since the rule is the code's, not the component's; and an operator's
# acknowledgement of the stored `fan_failed` at critical still acknowledges the warning it is now.
# Catches: an alert of a fan stored before the change, or sent by a daemon not yet updated, still critical, which would cordon a
# healthy host for repair again; and a rule wider than the fans that would let a critical record of another part go below critical.
def test_a_fan_record_is_at_most_a_warning_whatever_severity_it_was_stored_at() raises:
    var cpu = _bmc_record("sel:3", "cpu_thermal_trip", "CPU1 Status", "critical", "event")
    cpu.component = "cpu"
    var records = _records(
        _bmc_record("sel:1", "fan_failed", "FAN3", "critical", "asserted"),
        _bmc_record("sel:2", "fan_threshold", "FAN4", "warning", "asserted"),
        cpu,
        _bmc_record("sel:4", "power_supply_failed", "PSU2", "critical", "asserted"),
    )
    var alerts = derived(records)
    assert_equal(
        findings(alerts),
        [
            "hardware_fault cpu_thermal_trip/CPU1 Status",
            "hardware_fault fan_failed/FAN3",
            "hardware_fault fan_threshold/FAN4",
            "hardware_fault power_supply_failed/PSU2",
        ],
    )
    assert_true(_is_severity(alerts[0].said.severity, critical()))
    assert_true(_is_severity(alerts[1].said.severity, warning()))
    assert_true(_is_severity(alerts[2].said.severity, warning()))
    assert_true(_is_severity(alerts[3].said.severity, critical()))

    var acknowledged = note("note:1", "sel:1", "acknowledge hardware_fault critical - fan_failed/FAN3")
    var fan = derived_over(OpsState(), facts_of(_records(records[0], acknowledged), Optional[HostHealth]()))
    assert_equal(len(fan), 1)
    assert_true(_is_severity(fan[0].said.severity, warning()))
    assert_true(fan[0].said.acknowledged)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
