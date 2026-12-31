# =============================================================================
# inventory_enrolled.mojo -- the record the coordinator writes for a host enrolled without one.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/inventory_enrolled.rs: the part of the inventory that keeps every enrolled host
# in it. A host approved by an operator's click with no record that matches it (a Mac that came through the bootstrap package,
# whose serial no record holds; a server approved before its record was entered) is given one, from what it claimed when it
# enrolled (`claimed_record`): its host id; a Mac's serial; the data MACs among its claimed addresses that are universally
# administered unicast MACs (a bridge's or a virtual machine's made-up MAC may repeat on another host), at most `MAX_DATA_MACS`;
# and its claimed BMC MAC, so made. The record is added by `coordinator`, the name no operator token may take, which is how it
# reads as created at enrollment (`added_by`), and its notes say so and, for a Mac (a record that holds a serial), its platform.
# It names no host group nor role, so it has no approval window and approves nothing: the host was approved already, and a
# second key that claims the same serial or MAC waits for an operator, as a request that matches a closed record does. Its
# platform, which a record states only for a Linux server's network install, is left unstated.
#
# It is written right after the approval (`record_approved`) and, for the hosts enrolled before this, at the coordinator's
# start (`record_unrecorded`). Both are one change of the ops file per host, audited `record_add` by `coordinator`, whose edit
# reads the records as the change applies them to: a host some record already matches (one, or several), a host id a record
# holds, a MAC or a serial another record holds, or a full inventory writes nothing and is logged. So the start is idempotent,
# and several coordinators on one database write each record once. A host whose claims hold neither a Mac serial nor such a MAC
# (one enrolled by a release before claims), or a Mac whose claimed serial is not one a record may hold, gets none; the
# Inventory page lists it, without a record.
#
# A host the layout places as itself (`host:<id>`) whose host id a record holds has its place moved to the record
# (`inventory:<id>`), audited `layout_place`: the lab view joins a host with a record by the record's key (`place_with_record`).
# A host left without a record keeps its place.
#
# Differences from the Rust: the enrollment store is the `EnrolledHosts` seam; the refusal a log line names is its number.
# =============================================================================

from log import ArgStr, ArgU64, Field, error, info, warn

from hostkeeper_config.platform import Platform

from hostkeeper_coordinator_store.audit import AuditEntry, Named
from hostkeeper_coordinator_store.audit_actions import about
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.layout_types import Kind, Subject
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.consts import COORDINATOR

from hostkeeper_coordinator_groups.claims import Claims, is_universal_unicast
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.inventory_calls import ACTION_RECORD_ADD
from hostkeeper_coordinator_groups.inventory_match import (
    MAX_DATA_MACS,
    RecordIndex,
    describe,
    insert_sorted,
    is_serial,
    refused_beside,
)
from hostkeeper_coordinator_groups.layout_proto import LAYOUT_PLACE
from hostkeeper_coordinator_groups.layout_store import LayoutEdit
from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost, EnrolledHosts
from hostkeeper_coordinator_groups.sled_edit import with_place_moved

comptime NOTES: StaticString = "Recorded at enrollment from the host's claims."
"""The notes of a record written from a host's claims."""

comptime MAC_NOTES: StaticString = "Recorded at enrollment from the host's claims: a Mac (darwin-arm64)."
"""The notes of a Mac's record written from its claims: its platform with them."""

comptime WHEN_APPROVED: Int = 0
"""A record written right after an operator approved the host."""
comptime WHEN_START: Int = 1
"""A record written at the coordinator's start, for a host enrolled before."""

comptime _MATCHED: Int = -1
"""No record was written: a record matches the host already."""
comptime _STORE: Int = -2
"""No record was written: the ops store did not take the change."""


def when_reason(when: Int) -> String:
    """The start of the audit reason of a record written `when`."""
    if when == WHEN_APPROVED:
        return String("at enrollment, from the host's claims")
    return String("at the coordinator's start, for a host enrolled without one")


def claimed_record(host_id: String, claims: Claims, at_unix: UInt64) -> Optional[InventoryRecord]:
    """The record of the host `host_id` from what it claimed, `claims`, at `at_unix`, as the module says; none when the claims
    hold neither a Mac serial nor a data MAC that may be recorded, or a Mac serial a record may not hold (1 to 64 of
    `A-Za-z0-9._-`)."""
    var bmc = String()
    var claimed_bmc = claims.bmc()
    if claimed_bmc and is_universal_unicast(claimed_bmc.value()):
        bmc = claimed_bmc.value().copy()
    var data_macs = List[String]()
    var all = claims.data_macs()
    for i in range(len(all)):
        if len(data_macs) == MAX_DATA_MACS:
            break
        if is_universal_unicast(all[i]) and (bmc == "" or all[i] != bmc):
            data_macs.append(all[i].copy())
    # A Mac is matched by its serial alone, as claimed: one no record may hold would give a record the Mac never matches.
    var serial = claims.mac_serial.copy()
    if (serial != "" and not is_serial(serial)) or (len(data_macs) == 0 and serial == ""):
        return Optional[InventoryRecord]()
    var notes = String(NOTES)
    if serial != "":
        notes = String(MAC_NOTES)
    return Optional[InventoryRecord](
        InventoryRecord(
            host_id.copy(),
            String(),
            String(),
            data_macs^,
            bmc^,
            serial^,
            notes^,
            String(COORDINATOR),
            at_unix,
            0,
            Optional[RecordUse](),
            Optional[Platform](),
        )
    )


def record_enrolled[B: Backend](c: Coordinator[B], host: EnrolledHost, when: Int) -> Bool:
    """Writes the record of the enrolled `host` from its claims, `when` says, as one audited change of the ops file whose edit
    checks the records it is applied to: whether it was."""
    var host_id = host.node_id.copy()
    var made = claimed_record(host_id, host.claims, c.core.ops.unix_now())
    if not made:
        warn["an enrolled host claimed nothing a record holds: it has none", "hostkeeper_coordinator_groups.inventory_enrolled"](
            Field("host_id", ArgStr(host_id))
        )
        return False
    var record = made.take()
    var audit = AuditEntry.new(String(COORDINATOR), String(ACTION_RECORD_ADD))
    audit.node_id = Optional[String](host_id.copy())
    audit.reason = Optional[String](when_reason(when) + "; " + describe(record))
    var unwritten = 0
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        if len(RecordIndex(open.state.inventory).matching(host.claims)) > 0:
            unwritten = _MATCHED
            c.core.ops.abandon(open^)
        else:
            var refusal = refused_beside(open.state.inventory, record)
            if refusal != 0:
                unwritten = refusal
                c.core.ops.abandon(open^)
            else:
                insert_sorted(open.state.inventory, record.copy())
                _ = c.core.ops.land(open^, audit^)
    except e:
        failure = Optional[OpsError](e^)
    if failure:
        warn["no record was written for an enrolled host: the ops store did not take it", "hostkeeper_coordinator_groups.inventory_enrolled"](
            Field("why", ArgStr(String(failure.value()))), Field("host_id", ArgStr(host_id))
        )
        return False
    if unwritten == _MATCHED:
        return False
    if unwritten != 0:
        warn["no record was written for an enrolled host: the records refuse it", "hostkeeper_coordinator_groups.inventory_enrolled"](
            Field("refusal", ArgU64(UInt64(unwritten))), Field("host_id", ArgStr(host_id))
        )
        return False
    info["recorded an enrolled host from its claims", "hostkeeper_coordinator_groups.inventory_enrolled"](
        Field("host_id", ArgStr(host_id))
    )
    return True


def record_approved[B: Backend, E: EnrolledHosts](c: Coordinator[B], enrolled: E, host_id: String) -> Bool:
    """Writes the record of `host_id`, which an operator just approved, from its claims, when no record matches it (the module
    says how): whether one was written. Without enrollment, or for a host the store does not hold as enrolled, nothing is
    written."""
    var host = Optional[EnrolledHost]()
    try:
        if not enrolled.has_enrollment():
            return False
        try:
            _ = HostId.parse(host_id)
        except _:
            return False
        host = enrolled.enrolled_host(host_id)
    except why:
        error["cannot read an approved host: no record is written for it", "hostkeeper_coordinator_groups.inventory_enrolled"](
            Field("why", ArgStr(String(why))), Field("host_id", ArgStr(host_id))
        )
        return False
    # None: denied since, or not enrolled.
    if not host:
        return False
    return record_enrolled(c, host.value(), WHEN_APPROVED)


struct _PlaceMoved(LayoutEdit):
    """The move of a host's place to its record, and whether the layout had a place to move."""

    var source: Subject
    var to: Subject
    var moved: Bool

    def __init__(out self, var source: Subject, var to: Subject):
        self.source = source^
        self.to = to^
        self.moved = False

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        var next = with_place_moved(held, self.source, self.to)
        if next:
            self.moved = True
            return next.take()
        self.moved = False
        return held.copy()


def place_with_record[B: Backend](c: Coordinator[B], host_id: String):
    """Moves the place of the host `host_id` (`host:<id>`) to its record (`inventory:<id>`), when a record holds the host id (the
    lab view takes it as the host's) and the layout places the host and not the record, audited `layout_place` by `coordinator`;
    otherwise changes nothing. A move the layout or the audit cannot take is logged: place the server again from the lab view."""
    var recorded = False
    var inventory = c.core.ops.state().inventory.copy()
    for i in range(len(inventory)):
        if inventory[i].host_id == host_id:
            recorded = True
    if not recorded:
        return
    var edit = _PlaceMoved(Subject(Kind.HOST, host_id), Subject(Kind.INVENTORY, host_id))
    try:
        c.layout.change(edit)
    except why:
        error["a host's place was not moved to its record: place it from the lab view", "hostkeeper_coordinator_groups.inventory_enrolled"](
            Field("why", ArgStr(String(why))), Field("host_id", ArgStr(host_id))
        )
        return
    if not edit.moved:
        return
    var entry = about(Named(String(COORDINATOR)), String(LAYOUT_PLACE), edit.to.key())
    entry.reason = Optional[String]("moved from " + edit.source.key() + " to its record")
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        _ = c.core.ops.land(open^, entry^)
    except why:
        error["the audit line of a place moved to its record was not written", "hostkeeper_coordinator_groups.inventory_enrolled"](
            Field("why", ArgStr(String(why)))
        )


def record_unrecorded[B: Backend, E: EnrolledHosts](c: Coordinator[B], enrolled: E) -> Int:
    """At the coordinator's start: writes a record for every enrolled host no record matches, from its claims, and moves the
    place of each it wrote to the record (`place_with_record`). The number written; none when the enrolled hosts cannot be read
    (logged)."""
    var hosts: List[EnrolledHost]
    try:
        hosts = enrolled.enrolled_hosts()
    except why:
        error["cannot read the enrolled hosts: none is recorded at this start", "hostkeeper_coordinator_groups.inventory_enrolled"](
            Field("why", ArgStr(String(why)))
        )
        return 0
    var unmatched = List[Int]()
    var index = RecordIndex(c.core.ops.state().inventory)
    for i in range(len(hosts)):
        if len(index.matching(hosts[i].claims)) == 0:
            unmatched.append(i)
    var written = 0
    for i in range(len(unmatched)):
        if record_enrolled(c, hosts[unmatched[i]], WHEN_START):
            place_with_record(c, hosts[unmatched[i]].node_id)
            written += 1
    if written > 0:
        info["recorded the enrolled hosts no inventory record matched", "hostkeeper_coordinator_groups.inventory_enrolled"](
            Field("written", ArgU64(UInt64(written)))
        )
    return written
