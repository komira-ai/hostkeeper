# =============================================================================
# test_hardware_notes.mojo -- the note of a put back, written to the real hardware event log (hardware_notes.mojo): the maintenance
# package's `HardwareNotes` over this package's log.
# =============================================================================
#
# Ports, over the real log, the two tests of crates/hostkeeper-coordinator/src/maintenance_operator_tests.rs that read the log:
# a_host_held_for_repair_is_put_back_with_notes_and_not_retried (its log half: the note's every field, in the boot the host's health
# names, once for a repeated call) and a_put_back_stands_when_its_notes_cannot_be_written (the maintenance package's own tests of both
# run over its recording fake, `RecordingNotes`).
#
# New: the_note_is_stamped_with_the_machine_serial_and_a_lost_enrollment_is_a_failed_note (the stamp `write_own_records` puts on a
# record, and the error of an enrollment store that cannot be read), a_host_that_sent_no_health_is_read_in_no_boot.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.operator_maintenance import PutBackMaintenanceHostRequest
from hostkeeper_wire import HostId

from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.seams import EnrolledHost
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig, caller
from hostkeeper_coordinator_groups.testing_inventory import record as inventory_record
from hostkeeper_coordinator_maintenance.maintenance_operator import maintenance_put_back, put_back_note
from hostkeeper_coordinator_maintenance.testing_calls import (
    GROUP,
    MaintRig,
    UNIX,
    batch_policy,
    host_at,
    linux,
    of_kinds,
    run_of,
)
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, RunHost, Step
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_alerts.hardware_notes import log_notes, record_of
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.host_health import HealthReports
from hostkeeper_coordinator_alerts.log_records import digest_id, host_records
from hostkeeper_coordinator_alerts.testing_alerts import health_in
from hostkeeper_coordinator_alerts.testing_hardware import Faulty

comptime REPAIR = "run-1900000000-2"


def _held_for_repair() raises -> MaintRig:
    """The group `GROUP` with h1, held halted for repair in the run `REPAIR`, as the coordinator's cordon and the host's daemon leave it."""
    var rig = MaintRig()
    rig.put_group(GROUP, batch_policy(1, 0))
    rig.member(GROUP, "h1")
    rig.hear("h1", True, linux())
    var held = host_at("h1", GROUP, Step.HALTED, UNIX, of_kinds(Kind.REPAIR))
    held.reason = "held_for_repair"
    held.order_try = 1
    var rows = List[RunHost]()
    rows.append(held^)
    var run = run_of(REPAIR, rows^)
    run.kinds = of_kinds(Kind.REPAIR)
    run.host_ids = List[String]()
    run.host_ids.append("h1")
    run.host_group = String()
    run.drain_deadline_secs = Optional[UInt64](0)
    run.take_last_host = True
    run.by = "coordinator"
    var more = List[Run]()
    more.append(run^)
    rig.seed_runs(more^)
    return rig^


def _put_back(mut rig: MaintRig, log: Faulty, health: HealthReports) raises:
    """`Maintenance.PutBack` of h1 in the run `REPAIR` by the operator, its note written to `log`."""
    var notes = log_notes(rig.farm.world.rig.c.core, rig.farm.world.enrolled, log, health)
    _ = maintenance_put_back(
        rig.farm.world.rig.c,
        notes,
        caller(),
        PutBackMaintenanceHostRequest(String(REPAIR), "h1", "replaced DIMM D1"),
    )


# Proves: `PutBack` of a host held for repair writes the notes to the host's log as a `note` of the operator's (`raw` `put_back <run id>`,
# in the boot its health names, with the event id the hash of the note's parts, every field of the operator's note), and the same call
# again in the same second writes no second note.
# Catches: a put back whose notes are only in the audit, where the host's history does not show them, and a note written twice.
def test_a_host_held_for_repair_is_put_back_with_notes_and_not_retried() raises:
    var rig = _held_for_repair()
    var log = Faulty()
    var health = HealthReports()
    health.note(HostId.parse("h1"), health_in("b9"))
    _put_back(rig, log, health)
    assert_true(rig.runs()[0].hosts[0].queued.value() == Act.PUT_BACK)

    var parts = List[String]()
    parts.append("h1")
    parts.append("put_back")
    parts.append(String(REPAIR))
    parts.append(String(UNIX))
    parts.append("operator")
    parts.append("replaced DIMM D1")
    var want = Record()
    want.host_id = "h1"
    want.event_id = digest_id("note", parts)
    want.time_unix = UNIX
    want.observed_unix = UNIX
    want.boot_id = "b9"
    want.component = "host"
    want.severity = "info"
    want.state = "event"
    want.source = "operator"
    want.code = "note"
    want.message = "replaced DIMM D1"
    want.raw = "put_back " + String(REPAIR)
    want.by = "operator"
    var notes = host_records(log, HostId.parse("h1"))
    assert_equal(len(notes), 1)
    assert_equal(notes[0], want)

    _put_back(rig, log, health)
    assert_equal(len(host_records(log, HostId.parse("h1"))), 1)


# Proves: a put back whose notes the host's log refuses is taken all the same: the act is queued and audited, with the notes in the entry,
# and the log holds nothing.
# Catches: a host left cordoned because its log is down, and a put back refused after its change was stored.
def test_a_put_back_stands_when_its_notes_cannot_be_written() raises:
    var rig = _held_for_repair()
    var log = Faulty()
    log.fail_writes(True)
    var audited = len(rig.audit())

    _put_back(rig, log, HealthReports())

    assert_true(rig.runs()[0].hosts[0].queued.value() == Act.PUT_BACK)
    var entries = rig.audit()
    assert_equal(len(entries), audited + 1)
    assert_equal(entries[audited].reason.value(), "replaced DIMM D1 run " + String(REPAIR))
    assert_equal(len(host_records(log, HostId.parse("h1"))), 0)


# Proves: a note is written with the serial of the inventory record its host's enrollment matches, as every record the coordinator writes
# to a host's log is, a host no record matches has none, and an enrollment store that cannot be read is a failed note that writes nothing.
# Catches: a put back's note that names no machine, and an error of the enrollment swallowed into a note written without its serial.
def test_the_note_is_stamped_with_the_machine_serial_and_a_lost_enrollment_is_a_failed_note() raises:
    var rig = GroupsRig()
    var open = rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    open.state.inventory.append(inventory_record("host-a", List[String](), String(), "C02XYZ"))
    _ = rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
    var enrolled = FakeEnrolled()
    var matching = EnrolledHost("host-a", "web", String())
    matching.claims = Claims(List[String](), String(), "c02xyz")
    enrolled.enroll_host(matching^)
    enrolled.enroll("host-b", "web", String())
    var log = Faulty()
    var notes = log_notes(rig.c.core, enrolled, log, HealthReports())
    notes.write_note(HostId.parse("host-a"), put_back_note(HostId.parse("host-a"), "run-1-1", "op", "why", 77, "boot"))
    notes.write_note(HostId.parse("host-b"), put_back_note(HostId.parse("host-b"), "run-1-1", "op", "why", 77, "boot"))
    assert_equal(host_records(log, HostId.parse("host-a"))[0].machine_serial, "C02XYZ")
    assert_equal(host_records(log, HostId.parse("host-b"))[0].machine_serial, "")
    assert_equal(host_records(log, HostId.parse("host-a"))[0].observed_unix, rig.c.core.ops.unix_now())

    enrolled.break_reads()
    var lost = log_notes(rig.c.core, enrolled, log, HealthReports())
    var failed = String()
    try:
        lost.write_note(HostId.parse("host-c"), put_back_note(HostId.parse("host-c"), "run-1-1", "op", "why", 77, "boot"))
    except why:
        failed = String(why)
    assert_equal(failed, "the hardware event log could not be written: the enrollment store is lost")
    assert_equal(len(host_records(log, HostId.parse("host-c"))), 0)


# Proves: the boot of a host that sent no health is empty, and the record of a note has the note's fields and none of the log's stamps.
# Catches: a boot invented for a host that never reported one, and a record that carries a serial or an observation time before the log
# stamps it.
def test_a_host_that_sent_no_health_is_read_in_no_boot() raises:
    var rig = GroupsRig()
    var notes = log_notes(rig.c.core, FakeEnrolled(), Faulty(), HealthReports())
    assert_equal(notes.boot_id_of(HostId.parse("h1")), "")
    var health = HealthReports()
    health.note(HostId.parse("h1"), health_in("b3"))
    assert_equal(log_notes(rig.c.core, FakeEnrolled(), Faulty(), health).boot_id_of(HostId.parse("h1")), "b3")
    var written = record_of(put_back_note(HostId.parse("h1"), "run-1-1", "op", "why", 77, "b3"))
    assert_equal(written.machine_serial, "")
    assert_equal(written.observed_unix, 0)
    assert_equal(written.boot_id, "b3")
    assert_equal(written.by, "op")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
