# =============================================================================
# hardware_notes.mojo -- the put back's note in the host's hardware event log: the maintenance package's `HardwareNotes` over this
# package's log.
# =============================================================================
#
# Ports, for the alerts side, what crates/hostkeeper-coordinator/src/maintenance_operator.rs does with `write_own_records` after a
# `Maintenance.PutBack`: the note (`PutBackNote`, the fields of the Rust's `put_back_note`) is written to the log of its host as a
# record of the operator's, stamped as `write_own_records` stamps one (the host, the machine serial the enrollment's inventory record
# gives, the time now, each text cut to the bound a daemon's record keeps). The maintenance package stands below this one, so its
# `maintenance_put_back` takes the log as the trait `HardwareNotes`, and `LogNotes` is the implementation over this package's
# `HardwareLog`, the enrollment (`EnrolledHosts`) and the last healths the coordinator holds (`HealthReports`, for the boot).
#
# Differences from the Rust:
# - the Rust reads the inventory and the clock at the write; a `LogNotes` is made for one call and holds the inventory and the unix
#   second as they were when it was made, since the operations store cannot be held by a struct here. The second is the call's own.
# - a note the log refuses is a `NoteFailed` with the log's own words, which the put back logs.
# =============================================================================

from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_maintenance.maintenance_operator import HardwareNotes, NoteFailed, PutBackNote
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.inventory import InventoryRecord

from hostkeeper_coordinator_alerts.hardware_calls import machine_serial_in
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.host_health import HealthReports
from hostkeeper_coordinator_alerts.log_records import stamp_own


def record_of(note: PutBackNote) -> Record:
    """The record of the log that `note` is: every field the note has, and none of the stamps the log adds."""
    var out = Record()
    out.host_id = note.host_id.copy()
    out.event_id = note.event_id.copy()
    out.time_unix = note.time_unix
    out.boot_id = note.boot_id.copy()
    out.component = note.component.copy()
    out.severity = note.severity.copy()
    out.state = note.state.copy()
    out.source = note.source.copy()
    out.code = note.code.copy()
    out.message = note.message.copy()
    out.raw = note.raw.copy()
    out.by = note.by.copy()
    return out^


struct LogNotes[E: EnrolledHosts & Copyable & Deinitable, L: HardwareLog & Copyable](HardwareNotes, Movable):
    """The hardware event log a put back writes its note to, over the alerts package's log."""

    var enrolled: Self.E
    var log: Self.L
    var inventory: List[InventoryRecord]
    """The inventory the serials are matched in."""
    var unix: UInt64
    """The second the notes are stamped observed at."""
    var health: HealthReports
    """The last health each host sent: the boot a note is read in."""

    def __init__(
        out self,
        enrolled: Self.E,
        log: Self.L,
        var inventory: List[InventoryRecord],
        unix: UInt64,
        var health: HealthReports,
    ):
        self.enrolled = enrolled.copy()
        self.log = log.copy()
        self.inventory = inventory^
        self.unix = unix
        self.health = health^

    def boot_id_of(self, host: HostId) -> String:
        var last = self.health.last(host)
        if last:
            return last.value().boot_id.copy()
        return String()

    def write_note(mut self, host: HostId, var note: PutBackNote) raises NoteFailed:
        var serial: String
        try:
            serial = machine_serial_in(self.enrolled, self.inventory, host)
        except why:
            raise NoteFailed(String(why))
        var records = List[Record]()
        records.append(record_of(note))
        try:
            self.log.write(stamp_own(records, host, serial, self.unix))
        except why:
            raise NoteFailed(why.why)


def log_notes[
    B: Backend, E: EnrolledHosts & Copyable & Deinitable, L: HardwareLog & Copyable
](core: Core[B], enrolled: E, log: L, health: HealthReports) -> LogNotes[E, L]:
    """The notes of a put back made now over the log `log`: the inventory and the time the core holds, the hosts `enrolled`, and the
    boots the healths `health` name."""
    return LogNotes[E, L](enrolled, log, core.ops.state().inventory.copy(), core.ops.unix_now(), health.copy())
