# =============================================================================
# inventory_update.mojo -- `Enrollment.UpdateRecord`.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/inventory_update.rs: the part of the inventory that changes the data MACs, the
# BMC MAC and the notes of a record, and the memory installed in its server when the request gives it, and nothing else of it,
# so a record's role, host group, serial, platform, window and use survive a change of what the operator typed. The installed
# memory is not in the record: it is kept with the host's baseline (inventory_memory.mojo), after the record's change.
#
# Differences from the Rust: the audit line is built after the record is changed, inside the open change, where the Rust builds
# it inside its `decide_change` closure; the baseline is the `Baselines` seam.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.enrollment import (
    EnrollmentRefusal,
    InventoryRecord as ProtoRecord,
    UpdateRecordRequest,
    UpdateRecordResponse,
)
from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.caller import Caller, entry_proto
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.inventory_calls import (
    approve_waiting,
    enrolled_hosts_of,
    host_held,
    is_enrolled_in,
    record_proto,
)
from hostkeeper_coordinator_groups.inventory_match import describe as describe_record, record_macs
from hostkeeper_coordinator_groups.inventory_memory import describe, installed_memories, memory_of
from hostkeeper_coordinator_groups.inventory_record import macs_of, notes_of
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, operator_for, ops_refusal
from hostkeeper_coordinator_groups.seams import Baselines, EnrolledHosts

comptime _E = EnrollmentRefusal

comptime ACTION_RECORD_UPDATE: StaticString = "record_update"
"""The audit action of a record's MACs or notes changed."""


def update_record[B: Backend, S: Seams, E: EnrolledHosts, M: Baselines](
    c: Coordinator[B], mut seams: S, mut enrolled: E, mut baselines: M, caller: Caller, request: UpdateRecordRequest
) raises OperatorRefused -> UpdateRecordResponse:
    """`Enrollment.UpdateRecord`: sets the data MACs, the BMC MAC and the notes of the record of a host id to the ones given,
    checked as `AddRecord` checks them, and changes nothing else of the record. Under the ops file's lock, audited
    `record_update` with what the record then holds, and the installed memory when the request gives it. That memory (bytes and
    modules, both or neither, 0 and 0 to clear it) is set after the record's change, in the host's baseline. The answer's record
    is as kept, `enrolled` when a host already enrolled matches it, says what the enrollment store holds for its host id
    (`host_held`) and the installed memory the host has. Then a pending request that matches the record is approved by it, as at
    `AddRecord`.

    Refusals: `unauthorized`, `forbidden`, `invalid_host_id`, `invalid_request` (a MAC, the notes, more than `MAX_DATA_MACS` data
    MACs, a data MAC that is also the BMC MAC, or no data MAC on a record that holds no serial; one of the memory's two fields
    without the other, or bytes that are 0 with modules that are not, or the reverse), `no_record`, `record_conflict` (a MAC
    another record holds), `store_failed` (also when the enrolled hosts, or what the store holds for the host id, cannot be
    read: nothing is written then; and when the memory could not be kept, the record's change standing), `audit_unavailable`."""
    var by = operator_for(caller)
    var host_id: String
    try:
        host_id = HostId.parse(request.host_id).as_str()
    except _:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_HOST_ID)
    var macs = macs_of(request.data_macs, request.bmc_mac)
    var notes = notes_of(request.notes)
    var memory = memory_of(request)
    var hosts = enrolled_hosts_of(enrolled)
    var held = host_held(enrolled, host_id)
    var now = c.core.ops.unix_now()
    var refusal = 0
    var kept = Optional[InventoryRecord]()
    var is_enrolled = False
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var at = -1
        for i in range(len(open.state.inventory)):
            if open.state.inventory[i].host_id == host_id:
                at = i
        if at < 0:
            refusal = _E.ENROLLMENT_REFUSAL_NO_RECORD
            c.core.ops.abandon(open^)
        else:
            var record = open.state.inventory[at].copy()
            record.data_macs = macs.data.copy()
            record.bmc_mac = macs.bmc.copy()
            record.notes = notes.copy()
            if len(record.data_macs) == 0 and record.serial == "":
                refusal = _E.ENROLLMENT_REFUSAL_INVALID_REQUEST
                c.core.ops.abandon(open^)
            elif _taken(open.state.inventory, host_id, record):
                refusal = _E.ENROLLMENT_REFUSAL_RECORD_CONFLICT
                c.core.ops.abandon(open^)
            else:
                var audit = AuditEntry.of(by, String(ACTION_RECORD_UPDATE))
                audit.node_id = Optional[String](host_id.copy())
                if memory.given:
                    audit.reason = Optional[String](describe_record(record) + "; " + describe(memory.bytes, memory.modules))
                else:
                    audit.reason = Optional[String](describe_record(record))
                open.state.inventory[at] = record.copy()
                is_enrolled = is_enrolled_in(open.state.inventory, hosts, host_id)
                kept = Optional[InventoryRecord](record^)
                done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if refusal != 0:
        raise OperatorRefused(refusal)
    if failure:
        raise ops_refusal(failure.take(), _E.ENROLLMENT_REFUSAL_STORE_FAILED, _E.ENROLLMENT_REFUSAL_AUDIT_UNAVAILABLE)
    if memory.given:
        try:
            baselines.set_installed_memory(host_id, memory.bytes, memory.modules)
        except why:
            error["the installed memory could not be kept", "hostkeeper_coordinator_groups.inventory_update"](
                Field("why", ArgStr(String(why)))
            )
            raise OperatorRefused(_E.ENROLLMENT_REFUSAL_STORE_FAILED)
    var record = kept.take()
    var shown = record_proto(record, is_enrolled, held, now, c.core.in_group_mode())
    installed_memories(baselines).fill(shown)
    approve_waiting(c, seams, enrolled, record.host_id)
    return UpdateRecordResponse(Optional[ProtoRecord](shown^), Optional[ProtoEntry](entry_proto(done.take())))


def _taken(records: List[InventoryRecord], host_id: String, record: InventoryRecord) -> Bool:
    """Whether a MAC of `record` is one another record holds."""
    var new_macs = record_macs(record)
    for i in range(len(records)):
        if records[i].host_id == host_id:
            continue
        var held = record_macs(records[i])
        for j in range(len(held)):
            for k in range(len(new_macs)):
                if held[j] == new_macs[k]:
                    return True
    return False
