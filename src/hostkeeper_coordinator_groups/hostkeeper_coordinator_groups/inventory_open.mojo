# =============================================================================
# inventory_open.mojo -- `Enrollment.OpenRecord`, and the approval window's limits.
# =============================================================================
#
# The port of the `Coordinator` methods of crates/hostkeeper-coordinator/src/inventory_window.rs (`record_window`, `open_record`;
# `approve_waiting` is inventory_calls.mojo's, which the three calls that change a record share). The window itself
# (`RecordWindow`, `RecordUse`, the defaults) is the store's, and `state_at` and `mark_used` are inventory_match.mojo's.
#
# Differences from the Rust: the audit line is built inside the open change, where the Rust builds it inside its
# `decide_change` closure.
# =============================================================================

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_store.inventory_window import RecordWindow
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.enrollment import (
    EnrollmentRefusal,
    InventoryRecord as ProtoRecord,
    OpenRecordRequest,
    OpenRecordResponse,
)
from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.caller import Caller, entry_proto, optional_reason
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.inventory_calls import (
    approve_waiting,
    enrolled_hosts_of,
    host_held,
    is_enrolled_in,
    record_proto,
)
from hostkeeper_coordinator_groups.inventory_match import record_group
from hostkeeper_coordinator_groups.inventory_memory import installed_memories
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, operator_for, ops_refusal
from hostkeeper_coordinator_groups.seams import Baselines, EnrolledHosts

comptime _E = EnrollmentRefusal

comptime ACTION_RECORD_OPEN: StaticString = "record_open"
"""The audit action of a record's window opened again."""


def record_window[B: Backend](c: Coordinator[B]) -> RecordWindow:
    """The limits of the windows of new records (`--record-approve-for`, `--record-approve-max`)."""
    return c.core.ops.record_window()


def open_record[B: Backend, S: Seams, E: EnrolledHosts, M: Baselines](
    c: Coordinator[B], mut seams: S, mut enrolled: E, mut baselines: M, caller: Caller, request: OpenRecordRequest
) raises OperatorRefused -> OpenRecordResponse:
    """`Enrollment.OpenRecord`: opens the window of the record of a host id again, or moves the end of one still open, from
    now, as `AddRecord` opens it; changes nothing else of the record. Under the ops file's lock, audited `record_open` with the
    end and the reason. The answer's record is as kept, `enrolled` when a host already enrolled matches it, and says what the
    enrollment store holds for its host id (`host_held`). Then a pending request that matches the record is approved by it, as
    at `AddRecord`.

    Refusals: `unauthorized`, `forbidden`, `invalid_host_id`, `invalid_request` (the reason), `no_record`, `invalid_window` (see
    `RecordWindow.end`; also a record that names no group nor role), `record_used`, `store_failed` (also when the enrolled
    hosts, or what the store holds for the host id, cannot be read: nothing is written then), `audit_unavailable`."""
    var by = operator_for(caller)
    var host_id: String
    try:
        host_id = HostId.parse(request.host_id).as_str()
    except _:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_HOST_ID)
    var why = optional_reason(request.reason)
    if not why.valid:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var hosts = enrolled_hosts_of(enrolled)
    var held = host_held(enrolled, host_id)
    var window = c.core.ops.record_window()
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
        var end = UInt64(0)
        if at < 0:
            refusal = _E.ENROLLMENT_REFUSAL_NO_RECORD
        elif open.state.inventory[at].used:
            refusal = _E.ENROLLMENT_REFUSAL_RECORD_USED
        elif record_group(open.state.inventory[at]) == "":
            refusal = _E.ENROLLMENT_REFUSAL_INVALID_WINDOW
        else:
            try:
                end = window.end(request.approve_until_unix, request.approve_for_secs, True, now)
            except _:
                refusal = _E.ENROLLMENT_REFUSAL_INVALID_WINDOW
        if refusal != 0:
            c.core.ops.abandon(open^)
        else:
            open.state.inventory[at].approve_until_unix = end
            kept = Optional[InventoryRecord](open.state.inventory[at].copy())
            is_enrolled = is_enrolled_in(open.state.inventory, hosts, host_id)
            var audit = AuditEntry.of(by, String(ACTION_RECORD_OPEN))
            audit.node_id = Optional[String](host_id.copy())
            if why.reason:
                audit.reason = Optional[String](String("until ", end, "; ", why.reason.value()))
            else:
                audit.reason = Optional[String](String("until ", end))
            done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if refusal != 0:
        raise OperatorRefused(refusal)
    if failure:
        raise ops_refusal(failure.take(), _E.ENROLLMENT_REFUSAL_STORE_FAILED, _E.ENROLLMENT_REFUSAL_AUDIT_UNAVAILABLE)
    var record = kept.take()
    var shown = record_proto(record, is_enrolled, held, now, c.core.in_group_mode())
    installed_memories(baselines).fill(shown)
    approve_waiting(c, seams, enrolled, record.host_id)
    return OpenRecordResponse(Optional[ProtoRecord](shown^), Optional[ProtoEntry](entry_proto(done.take())))
