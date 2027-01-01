# =============================================================================
# test_alerts_repair.mojo -- the repair cordon over a coordinator: which alerts cordon (thermal and fan warnings alone never do), the run
# and the note an alert that cordons makes, an observation repeated, a second alert that joins the run, a host put back and a new alert
# after it, and a log that could not be read, a note the log refuses and a change the store refuses.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_repair_tests.rs: only_critical_faults_and_shortages_of_memory_cpus_or_disks_cordon,
# a_critical_fault_cordons_its_host_once_with_a_run_an_entry_and_a_note, a_second_alert_of_a_cordoned_host_joins_its_run,
# a_joined_reason_is_cut_to_its_bound, a_host_put_back_is_cordoned_again_by_a_new_alert_alone,
# a_note_the_log_refuses_is_written_at_the_next_observation, nothing_is_cordoned_while_a_log_could_not_be_read,
# a_change_the_store_refuses_cordons_nothing_until_it_is_taken, the_note_of_an_alert_of_no_component_names_the_host,
# thermal_warnings_alone_never_cordon_and_a_memory_fault_still_does,
# a_repair_turn_put_back_before_it_drained_is_not_cordoned_again_by_its_standing_alert and
# fan_alerts_alone_never_cordon_and_a_cpu_thermal_trip_still_does (12 of 12). Each coordinator reads a fixed time; none reads a clock.
#
# Differences: the coordinator is a `NoteRig` (testing_notes.mojo), its time `NOW`; the run the Rust builds with `Run::holds_for_repair`
# is `holds_for_repair` of the maintenance package; the put back of the last test writes its note to the real log (`log_notes`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import AlertKind, AlertSeverity
from hostkeeper_proto.operator_maintenance import PutBackMaintenanceHostRequest
from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.bridge import run_cordons_for_repair
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import SELF, packages_of
from hostkeeper_coordinator_maintenance.maintenance_operator import maintenance_put_back
from hostkeeper_coordinator_maintenance.maintenance_runs import holds_for_repair, new_id
from hostkeeper_coordinator_store.maintenance_runs import Kind as RunKind
from hostkeeper_coordinator_store.maintenance_runs import Run, Step

from hostkeeper_coordinator_alerts.alerts import Observed
from hostkeeper_coordinator_alerts.hardware_notes import log_notes
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts
from hostkeeper_coordinator_alerts.log_records import digest_id
from hostkeeper_coordinator_alerts.repair import MAX_REASON_BYTES, cordons, repair_note, repair_run
from hostkeeper_coordinator_alerts.testing_alerts import health_in, one_record
from hostkeeper_coordinator_alerts.testing_notes import (
    FINDING,
    NAMED,
    NOW,
    NoteRig,
    alert_of_kind,
    dimm,
    fault,
    host,
    sorted_strings,
)

comptime _CRITICAL = AlertSeverity.ALERT_SEVERITY_CRITICAL
comptime _WARNING = AlertSeverity.ALERT_SEVERITY_WARNING


def _events(*ids: String) -> List[String]:
    var out = List[String]()
    for id in ids:
        out.append(id)
    return out^


def _abouts(records: List[Record]) -> List[String]:
    """The records each of `records` is about, in their order."""
    var out = List[String]()
    for i in range(len(records)):
        out.append(records[i].about.copy())
    return out^


def _fault_of(name: String) -> List[Observed]:
    """A critical fault of `name`'s memory as an observation finds it."""
    var found = alert_of_kind(Kind.HARDWARE_FAULT, "memory", Optional[Int](_CRITICAL), _events("sel:1"), name)
    found.subject.finding = String(FINDING)
    var out = List[Observed]()
    out.append(Observed(found^, NOW))
    return out^


def _cordoned(rig: NoteRig, name: String) -> Bool:
    """Whether a repair run orders `name` out of service (its turn has started and not ended)."""
    var runs = rig.runs()
    for i in range(len(runs)):
        if run_cordons_for_repair(runs[i], name):
            return True
    return False


def _read_facts() -> HealthFacts:
    """Facts of a coordinator that read every log."""
    var facts = HealthFacts()
    facts.read = True
    return facts^


# Proves: a critical `hardware_fault`, a critical `storage_failing` and a `capacity_regressed` of memory, CPUs or disks cordon their host;
# a warning fault, a warning disk, a short NIC, a full filesystem (no record), an alert of no record and an alert of another kind do not.
# Catches: a warning that takes a host out of service, a NIC's lost carrier that drains a host, and a cordon of an alert no record names (a
# full disk an operator clears by deleting files).
def test_only_critical_faults_and_shortages_of_memory_cpus_or_disks_cordon() raises:
    var none = Optional[Int]()
    var critical = Optional[Int](_CRITICAL)
    var warning = Optional[Int](_WARNING)
    assert_true(cordons(alert_of_kind(Kind.HARDWARE_FAULT, "memory", critical, _events("sel:1"))))
    assert_false(cordons(alert_of_kind(Kind.HARDWARE_FAULT, "cpu", warning, _events("sel:1"))))
    assert_false(cordons(alert_of_kind(Kind.HARDWARE_FAULT, "memory", none, _events("sel:1"))))
    assert_true(cordons(alert_of_kind(Kind.STORAGE_FAILING, "disk", critical, _events("sel:1"))))
    assert_false(cordons(alert_of_kind(Kind.STORAGE_FAILING, "disk", warning, _events("sel:1"))))
    assert_true(cordons(alert_of_kind(Kind.CAPACITY_REGRESSED, "memory", none, _events("sel:1"))))
    assert_true(cordons(alert_of_kind(Kind.CAPACITY_REGRESSED, "cpu", none, _events("sel:1"))))
    assert_true(cordons(alert_of_kind(Kind.CAPACITY_REGRESSED, "disk", none, _events("sel:1"))))
    assert_false(cordons(alert_of_kind(Kind.CAPACITY_REGRESSED, "pcie", none, _events("sel:1"))))
    assert_false(cordons(alert_of_kind(Kind.UNEXPECTED_REBOOT, "host", critical, _events("sel:1"))))
    assert_false(cordons(alert_of_kind(Kind.STORAGE_FAILING, "disk", critical, List[String]())))


# Proves: a critical fault of `d1`'s memory, at its observation, stores one run of the coordinator's: the kind `repair` on `d1` alone, no
# window, no batch, no drain deadline, the group's last host taken, `d1` waiting, the reason `repair: hardware_fault <finding>`; audits it
# `maintenance_schedule` by `coordinator`, the reason followed by `run <id>`; and writes one note of the coordinator's to `d1`'s log, about
# the fault's first record, in the boot `d1`'s health names. A second observation of the same alert changes nothing.
# Catches: an alert that cordons nothing, a run another run's batch or window holds back, a cordon no one can find in the audit or the
# log, and a run or note at every observation.
def test_a_critical_fault_cordons_its_host_once_with_a_run_an_entry_and_a_note() raises:
    var rig = NoteRig()
    rig.station.reads.health.note(host("d1"), health_in("b7"))
    rig.write("d1", one_record(dimm("sel:1", NOW - 60, "DIMM D1")))
    _ = rig.observe()

    var id = new_id(List[Run](), NOW)
    var reason = "repair: " + String(NAMED)
    var held = rig.runs()
    assert_equal(len(held), 1)
    assert_true(held[0] == repair_run(id, host("d1"), "", reason, NOW))
    assert_equal(len(held[0].kinds), 1)
    assert_true(held[0].kinds[0] == RunKind.REPAIR)
    assert_equal(len(held[0].host_ids), 1)
    assert_equal(held[0].host_ids[0], "d1")
    assert_equal(held[0].drain_deadline_secs.value(), 0)
    assert_true(held[0].take_last_host)
    assert_false(Bool(held[0].batch))
    assert_equal(held[0].by, "coordinator")
    assert_true(held[0].hosts[0].step == Step.WAITING)
    assert_true(holds_for_repair(held[0], "d1"))
    assert_false(run_cordons_for_repair(held[0], "d1"))

    var entries = rig.scheduled()
    assert_equal(len(entries), 1)
    assert_equal(entries[0].by, "coordinator")
    assert_equal(entries[0].node_id.value(), "d1")
    assert_false(Bool(entries[0].host_group))
    assert_equal(entries[0].reason.value(), reason + " run " + id)

    var notes = rig.repair_notes("d1")
    var parts = List[String]()
    parts.append("d1")
    parts.append("repair")
    parts.append(id.copy())
    parts.append("sel:1")
    var want = Record()
    want.host_id = "d1"
    want.event_id = digest_id("note", parts)
    want.time_unix = NOW
    want.observed_unix = NOW
    want.boot_id = "b7"
    want.component = "memory"
    want.severity = "info"
    want.state = "event"
    want.source = "coordinator"
    want.code = "note"
    want.message = "cordoned for repair: " + String(NAMED) + "; drained and held until put back"
    want.raw = "repair " + id + " " + String(NAMED)
    want.about = "sel:1"
    want.by = "coordinator"
    assert_equal(notes, one_record(want^))

    _ = rig.observe()
    assert_equal(len(rig.runs()), 1)
    assert_equal(len(rig.scheduled()), 1)
    assert_equal(rig.repair_notes("d1"), notes)


# Proves: a second alert that cordons a host already cordoned joins its run: `; <kind> <finding>` is added to the run's reason, audited the
# same way, and noted about its own first record, with no second run.
# Catches: two repair runs of one host (the second waiting on the first, which never ends before a put back) and an alert that cordoned the
# host with no word of it in the run.
def test_a_second_alert_of_a_cordoned_host_joins_its_run() raises:
    var rig = NoteRig()
    rig.write("d1", one_record(dimm("sel:1", NOW - 60, "DIMM D1")))
    _ = rig.observe()
    rig.write("d1", one_record(dimm("sel:2", NOW - 30, "DIMM D2")))
    _ = rig.observe()

    var id = new_id(List[Run](), NOW)
    var reason = "repair: " + String(NAMED) + "; hardware_fault memory_uncorrectable/DIMM D2"
    var held = rig.runs()
    assert_equal(len(held), 1)
    assert_equal(held[0].reason, reason)
    var entries = rig.scheduled()
    assert_equal(len(entries), 2)
    assert_equal(entries[1].reason.value(), reason + " run " + id)
    # Both notes are of one second: the log orders them by id.
    assert_equal(sorted_strings(_abouts(rig.repair_notes("d1"))), _events("sel:1", "sel:2"))


# Proves: a repair run's reason that a joining alert takes past its bound is cut to `MAX_REASON_BYTES`, keeps its start and the joined
# alert's, and is audited once more.
# Catches: a reason that grows past what the stores and the console take.
def test_a_joined_reason_is_cut_to_its_bound() raises:
    var rig = NoteRig()
    rig.write("d1", one_record(dimm("sel:1", NOW - 60, "DIMM D1")))
    _ = rig.observe()
    var seeded = rig.runs()
    seeded[0].reason = String("r") * 230
    rig.rig.store_runs(seeded^)
    rig.write("d1", one_record(dimm("sel:2", NOW - 30, "DIMM D2")))
    _ = rig.observe()
    var reason = rig.runs()[0].reason.copy()
    assert_equal(reason.byte_length(), MAX_REASON_BYTES)
    assert_true(reason.startswith(String("r") * 230 + "; hardware_fault memory_"))
    assert_equal(len(rig.scheduled()), 2)


# Proves: a host whose repair turn ended (an operator put it back) is not cordoned again by the alert that cordoned it, still standing; a
# new alert of it stores a new repair run.
# Catches: a host drained again at every observation after its put back while the alert stands, and a host never cordoned again once it was.
def test_a_host_put_back_is_cordoned_again_by_a_new_alert_alone() raises:
    var rig = NoteRig()
    rig.write("d1", one_record(dimm("sel:1", NOW - 60, "DIMM D1")))
    _ = rig.observe()
    var seeded = rig.runs()
    seeded[0].hosts[0].step = Step.DONE
    rig.rig.store_runs(seeded^)
    _ = rig.observe()
    assert_equal(len(rig.runs()), 1)

    rig.write("d1", one_record(dimm("sel:3", NOW - 10, "DIMM D3")))
    _ = rig.observe()
    var held = rig.runs()
    assert_equal(len(held), 2)
    var fresh = -1
    for i in range(len(held)):
        if holds_for_repair(held[i], "d1"):
            fresh = i
    assert_true(fresh >= 0)
    assert_equal(held[fresh].reason, "repair: hardware_fault memory_uncorrectable/DIMM D3")
    assert_equal(held[fresh].id, "run-" + String(NOW) + "-2")


# Proves: when the log refuses the note, the run and its entry are stored all the same; the next observation writes the note and neither
# joins the alert to the run again nor audits.
# Catches: a note lost for good (the alert would cordon the host again after its put back), and a reason that names one alert twice.
def test_a_note_the_log_refuses_is_written_at_the_next_observation() raises:
    var rig = NoteRig()
    rig.write("d1", one_record(dimm("sel:1", NOW - 60, "DIMM D1")))
    rig.station.log.fail_writes(True)
    _ = rig.observe()
    assert_equal(len(rig.runs()), 1)
    assert_equal(len(rig.repair_notes("d1")), 0)

    rig.station.log.fail_writes(False)
    _ = rig.observe()
    var held = rig.runs()
    assert_equal(len(held), 1)
    assert_equal(held[0].reason, "repair: " + String(NAMED))
    assert_equal(len(rig.scheduled()), 1)
    assert_equal(len(rig.repair_notes("d1")), 1)


# Proves: nothing is cordoned while a log could not be read, nor for an alert whose host is no host id.
# Catches: a cordon decided on part of a log (a host cordoned again by an alert whose note the unread log holds).
def test_nothing_is_cordoned_while_a_log_could_not_be_read() raises:
    var rig = NoteRig()
    rig.cordon(_fault_of("d1"), HealthFacts())
    rig.cordon(_fault_of("not a host!"), _read_facts())
    assert_equal(len(rig.runs()), 0)
    assert_equal(len(rig.repair_notes("d1")), 0)


# Proves: a change the store refuses stores no run and writes no note; once the store takes changes again the same alert cordons its host,
# the run's host in the group the host is enrolled in, and the entry naming that group.
# Catches: a note that says the host is cordoned when no run holds it (it would never be cordoned), and a turn with no group.
def test_a_change_the_store_refuses_cordons_nothing_until_it_is_taken() raises:
    var rig = NoteRig()
    _ = rig.rig.farm.world.put("web", packages_of(String(SELF)))
    rig.rig.farm.world.host("h1", "web")
    rig.rig.farm.world.rig.fake.fail()
    rig.cordon(_fault_of("h1"), _read_facts())
    assert_equal(len(rig.runs()), 0)
    assert_equal(len(rig.records_of("h1")), 0)

    rig.rig.farm.world.rig.fake.heal()
    rig.cordon(_fault_of("h1"), _read_facts())
    var held = rig.runs()
    assert_equal(len(held), 1)
    assert_equal(held[0].host_group, "")
    assert_equal(held[0].hosts[0].host_group, "web")
    var entries = rig.scheduled()
    assert_equal(entries[len(entries) - 1].host_group.value(), "web")
    assert_equal(len(rig.records_of("h1")), 1)


# Proves: the note of an alert of the host's own records (no component) names the component `host`, as every record must name one.
# Catches: a note the log refuses for good for an empty component, so the alert cordons the host again after its put back.
def test_the_note_of_an_alert_of_no_component_names_the_host() raises:
    var found = alert_of_kind(Kind.HARDWARE_FAULT, "", Optional[Int](_CRITICAL), _events("sel:9"))
    var written = repair_note(host("d1"), "run-1-1", found, NOW, "")
    assert_equal(written.component, "host")
    assert_equal(written.about, "sel:9")


def _thermal(event_id: String, time_unix: UInt64, source: String, subject: String, state: String) -> Record:
    """A `thermal_critical` record of `source` about `subject`, at warning: an hwmon sensor at its `crit`, or the BMC's serious
    temperature event."""
    var out = Record()
    out.event_id = event_id.copy()
    out.time_unix = time_unix
    out.component = "thermal"
    out.subject = subject.copy()
    out.severity = "warning"
    out.state = state.copy()
    out.source = source.copy()
    out.code = "thermal_critical"
    out.message = "Sensor " + subject + " at or over its critical"
    return out^


def _hot(subject: String, second: UInt64) -> Record:
    return _thermal("hwmon:" + subject + ":hot:" + String(second), second, "hwmon", subject, "asserted")


def _faults(observed: List[Observed]) -> List[String]:
    """The finding and the severity of each `hardware_fault` of `observed`, as text, sorted."""
    var out = List[String]()
    for i in range(len(observed)):
        if observed[i].alert.subject.kind == Kind.HARDWARE_FAULT:
            var severity = String("none")
            if observed[i].alert.said.severity:
                severity = String(observed[i].alert.said.severity.value().number())
            out.append(observed[i].alert.subject.finding + " @" + severity)
    return sorted_strings(out^)


# Proves: a host whose only hardware records are `thermal_critical` warnings (three hwmon sensors, one of them hot, cooled and hot again,
# and one of the BMC's) raises one warning `hardware_fault` for each sensor, and no observation of them, however often, stores a repair
# run, an audit entry or a note; a critical uncorrectable memory error of the same host still cordons it, with a reason that names the
# memory alone.
# Catches: a CPU that throttles itself under load taking its host out of service and holding every release from it, and a burst of thermal
# warnings counted up to a repair cause.
def test_thermal_warnings_alone_never_cordon_and_a_memory_fault_still_does() raises:
    var rig = NoteRig()
    var core = "coretemp/Core 17"
    var cooled = _thermal("hwmon:" + core + ":cool:" + String(NOW - 500), NOW - 500, "hwmon", core, "deasserted")
    cooled.about = "hwmon:" + core + ":hot:" + String(NOW - 600)
    var records = List[Record]()
    records.append(_hot(core, NOW - 600))
    records.append(cooled^)
    records.append(_hot(core, NOW - 400))
    records.append(_hot("coretemp/Package id 1", NOW - 300))
    records.append(_hot("coretemp/Core 3", NOW - 200))
    records.append(_thermal("sel:7", NOW - 100, "sel", "CPU1 Temp", "event"))
    rig.write("d1", records^)
    _ = rig.observe()
    _ = rig.observe()
    var faults = _faults(rig.observe())
    var warning = " @" + String(_WARNING)
    var want = List[String]()
    want.append("thermal_critical/CPU1 Temp" + warning)
    want.append("thermal_critical/coretemp/Core 17" + warning)
    want.append("thermal_critical/coretemp/Core 3" + warning)
    want.append("thermal_critical/coretemp/Package id 1" + warning)
    assert_equal(faults, want)
    assert_equal(len(rig.runs()), 0)
    assert_equal(len(rig.scheduled()), 0)
    assert_equal(len(rig.repair_notes("d1")), 0)

    rig.write("d1", one_record(dimm("sel:8", NOW - 60, "DIMM D1")))
    _ = rig.observe()
    var held = rig.runs()
    assert_equal(len(held), 1)
    assert_equal(held[0].reason, "repair: " + String(NAMED))
    assert_equal(_abouts(rig.repair_notes("d1")), _events("sel:8"))


# Proves: a critical memory fault cordons its host; once its repair turn is ordered and refused by the daemon (staging with the refusal as
# its reason) the host is cordoned, and an operator's put back of that turn, with the fault still standing, ends the turn done and the
# cordon; the next observation of the same fault stores no second run and does not cordon the host again, since the repair note of the
# fault's first record stands. A new record of a new episode would.
# Catches: a host put back while its hardware alert stands that is cordoned again at the next observation, so a put back of a turn that
# never drained lifts the cordon for an instant only.
def test_a_repair_turn_put_back_before_it_drained_is_not_cordoned_again_by_its_standing_alert() raises:
    var rig = NoteRig()
    rig.write("d1", one_record(fault("sel:7", NOW - 60, "memory", "memory_uncorrectable", "DIMM D1", "critical")))
    _ = rig.observe()
    assert_equal(len(rig.runs()), 1)
    assert_false(_cordoned(rig, "d1"))
    var seeded = rig.runs()
    seeded[0].hosts[0].step = Step.STAGING
    seeded[0].hosts[0].order_try = 1
    seeded[0].hosts[0].reason = "invalid_order: the order's maintain.kinds"
    rig.rig.store_runs(seeded^)
    assert_true(_cordoned(rig, "d1"))

    var run_id = rig.runs()[0].id.copy()
    var notes = log_notes(
        rig.rig.farm.world.rig.c.core, rig.rig.farm.world.enrolled, rig.station.log, rig.station.reads.health
    )
    _ = maintenance_put_back(
        rig.rig.farm.world.rig.c,
        notes,
        caller(),
        PutBackMaintenanceHostRequest(run_id, "d1", "DIMM reseated; the alert is stale"),
    )
    assert_true(rig.runs()[0].hosts[0].step == Step.DONE)
    assert_false(_cordoned(rig, "d1"))

    _ = rig.observe()
    var held = rig.runs()
    assert_equal(len(held), 1)
    assert_false(holds_for_repair(held[0], "d1"))
    assert_false(_cordoned(rig, "d1"))


def _fan(event_id: String, code: String, subject: String, severity: String) -> Record:
    """A fan record of the BMC's in `d1`'s log, about `subject`, with `code` at `severity`, asserted."""
    var out = Record()
    out.event_id = event_id.copy()
    out.time_unix = NOW - 300
    out.component = "thermal"
    out.subject = subject.copy()
    out.severity = severity.copy()
    out.state = "asserted"
    out.source = "sel"
    out.code = code.copy()
    out.message = "Fan below its lower critical threshold on " + subject
    return out^


# Proves: a host whose only open alerts are of its fans (a `fan_threshold` warning, and a `fan_failed` record a daemon of the release
# before stored at critical) has two warning `hardware_fault` alerts, and no observation of them, however often, stores a repair run, an
# audit entry or a note; a critical `cpu_thermal_trip` of the same host still cordons it, with a reason that names the thermal trip alone.
# Catches: a fan idling at its board's factory lower limit, or an old `fan_failed` record still standing after the update, taking a healthy
# host out of service; and a real cooling failure, told by the CPU's thermal trip, no longer cordoning.
def test_fan_alerts_alone_never_cordon_and_a_cpu_thermal_trip_still_does() raises:
    var rig = NoteRig()
    var records = List[Record]()
    records.append(_fan("sel:1", "fan_failed", "FAN3", "critical"))
    records.append(_fan("sel:2", "fan_threshold", "FAN4", "warning"))
    rig.write("d1", records^)
    _ = rig.observe()
    _ = rig.observe()
    var faults = _faults(rig.observe())
    var warning = " @" + String(_WARNING)
    var want = List[String]()
    want.append("fan_failed/FAN3" + warning)
    want.append("fan_threshold/FAN4" + warning)
    assert_equal(faults, want)
    assert_equal(len(rig.runs()), 0)
    assert_equal(len(rig.scheduled()), 0)
    assert_equal(len(rig.repair_notes("d1")), 0)

    rig.write("d1", one_record(fault("sel:9", NOW - 60, "cpu", "cpu_thermal_trip", "CPU1 Status", "critical")))
    _ = rig.observe()
    var held = rig.runs()
    assert_equal(len(held), 1)
    assert_equal(held[0].reason, "repair: hardware_fault cpu_thermal_trip/CPU1 Status")
    assert_equal(_abouts(rig.repair_notes("d1")), _events("sel:9"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
