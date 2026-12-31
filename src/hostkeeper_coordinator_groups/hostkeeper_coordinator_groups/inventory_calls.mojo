# =============================================================================
# inventory_calls.mojo -- `Enrollment.AddRecord`, `ListRecords` and `RemoveRecord`, and how a record is said.
# =============================================================================
#
# The port of the `Coordinator` methods and the proto functions of crates/hostkeeper-coordinator/src/inventory.rs: `add_record`,
# `list_records`, `remove_record`, `enrolled_hosts`, `enrolled_host`, `host_held`, `record_proto`, `platform_proto`,
# `held_proto`, `page_size`, `unreadable` and `show_inventory`. The matching of records is inventory_match.mojo's, the checks of
# a request's fields inventory_record.mojo's.
#
# Differences from the Rust: each call is a function over the `Coordinator`, taking the seams it reads (the fleet's `Seams`, the
# enrollment store `EnrolledHosts`, the baselines `Baselines`); a refusal is raised as `OperatorRefused` with the number of the
# `EnrollmentRefusal` value; `show_inventory` takes the record index of a list of records.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_config.platform import Platform

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.enrollment import (
    AddRecordRequest,
    AddRecordResponse,
    EnrollmentRefusal,
    HostHeld,
    InventoryRecord as ProtoRecord,
    ListRecordsRequest,
    ListRecordsResponse,
    RecordState,
    RemoveRecordRequest,
    RemoveRecordResponse,
)
from hostkeeper_proto.operator import Host as ProtoHost
from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, valid_reason
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.inventory_match import (
    MAX_PAGE,
    RecordIndex,
    describe,
    insert_sorted,
    record_group,
    refused_beside,
    state_at,
)
from hostkeeper_coordinator_groups.inventory_memory import Memories, installed_memories
from hostkeeper_coordinator_groups.inventory_record import record_of
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, operator_for, ops_refusal
from hostkeeper_coordinator_groups.seams import Baselines, EnrolledError, EnrolledHost, EnrolledHosts

comptime _E = EnrollmentRefusal

comptime ACTION_RECORD_ADD: StaticString = "record_add"
"""The audit action of a record added."""
comptime ACTION_RECORD_REMOVE: StaticString = "record_remove"
"""The audit action of a record removed."""


def unreadable(why: EnrolledError) -> OperatorRefused:
    """What to answer, and log, when the enrolled hosts cannot be read: `store_failed`."""
    error["cannot read the enrolled hosts", "hostkeeper_coordinator_groups.inventory_calls"](
        Field("why", ArgStr(String(why)))
    )
    return OperatorRefused(_E.ENROLLMENT_REFUSAL_STORE_FAILED)


def enrolled_hosts_of[E: EnrolledHosts](enrolled: E) raises OperatorRefused -> List[EnrolledHost]:
    """Every enrolled host, none without enrollment; `store_failed` when they cannot be read."""
    try:
        return enrolled.enrolled_hosts()
    except why:
        raise unreadable(why)


def host_held[E: EnrolledHosts](enrolled: E, host_id: String) raises OperatorRefused -> Int:
    """What the enrollment store holds for the host id `host_id`, as the number of a `HostHeld`: `HOST_HELD_UNSPECIFIED`
    without enrollment, which has no store to read, and `HOST_HELD_NONE` for an id the store cannot hold; `store_failed` when
    the id's records cannot be read."""
    if not enrolled.has_enrollment():
        return HostHeld.HOST_HELD_UNSPECIFIED
    try:
        _ = HostId.parse(host_id)
    except _:
        return HostHeld.HOST_HELD_NONE
    try:
        return enrolled.held(host_id)
    except why:
        raise unreadable(why)


def held_in[B: Backend](c: Coordinator[B]) -> Optional[List[String]]:
    """The names of the host groups the coordinator holds, when it places hosts by group: none for one that does not
    (`held_in` of enrollment/groups.rs)."""
    if not c.core.in_group_mode():
        return Optional[List[String]]()
    return Optional[List[String]](c.core.desired.held_copy().host_groups.groups.keys())


def platform_proto(platform: Platform) -> ProtoPlatform:
    """A platform as `hostkeeper.agent.v1` says it."""
    if platform == Platform.LINUX_X86_64:
        return ProtoPlatform(ProtoPlatform.PLATFORM_LINUX_X86_64)
    if platform == Platform.LINUX_ARM64:
        return ProtoPlatform(ProtoPlatform.PLATFORM_LINUX_ARM64)
    return ProtoPlatform(ProtoPlatform.PLATFORM_DARWIN_ARM64)


def record_proto(record: InventoryRecord, enrolled: Bool, held: Int, now: UInt64, by_group: Bool) -> ProtoRecord:
    """`record` as `hostkeeper.operator.v1` says it at `now`; `enrolled` when a host is enrolled against it, and `held` what the
    enrollment store holds for its host id (a `HostHeld` number). `by_group` from a coordinator that holds host groups: the
    record's group is its `host_group` and its `role`."""
    var group = String()
    if by_group:
        group = record_group(record)
    var role = record.role.copy()
    if by_group:
        role = group.copy()
    var used_by = String()
    var used_unix = UInt64(0)
    if record.used:
        used_by = record.used.value().request_id.copy()
        used_unix = record.used.value().at_unix
    var platform = ProtoPlatform(ProtoPlatform.PLATFORM_UNSPECIFIED)
    if record.platform:
        platform = platform_proto(record.platform.value())
    return ProtoRecord(
        record.host_id.copy(),
        role^,
        record.data_macs.copy(),
        record.bmc_mac.copy(),
        record.serial.copy(),
        record.notes.copy(),
        record.by.copy(),
        record.at_unix,
        enrolled,
        HostHeld(held),
        record.approve_until_unix,
        state_at(record, now),
        used_by^,
        used_unix,
        platform,
        group^,
        String(),
        0,
        0,
    )


def page_size(limit: UInt32) -> Int:
    """How many records a page of `limit` holds: `MAX_PAGE` for 0 or above it."""
    if limit == 0 or Int(limit) > MAX_PAGE:
        return MAX_PAGE
    return Int(limit)


def show_inventory(mut host: ProtoHost, enrolled: Optional[EnrolledHost], index: RecordIndex):
    """Fills in what the host inventory says of `host`, enrolled as `enrolled` (none when it is not): when it was approved, when
    its first heartbeat since then was accepted, when its first heartbeat that reported a managed service serving was, and the
    record its claims match, if one does."""
    if not enrolled:
        return
    ref held = enrolled.value()
    host.enrolled_unix = held.approved_unix
    host.first_heartbeat_unix = held.first_heartbeat_unix.copy()
    host.first_serving_unix = held.first_serving_unix.copy()
    var at = index.matched(held.claims)
    if at:
        ref record = index.records[at.value()]
        host.inventory_record_id = record.host_id.copy()
        host.data_macs = record.data_macs.copy()
        host.bmc_mac = record.bmc_mac.copy()
        host.serial = record.serial.copy()


def _add_locked[B: Backend, E: EnrolledHosts, M: Baselines](
    c: Coordinator[B], mut enrolled: E, mut baselines: M, by: Operator, request: AddRecordRequest
) raises OperatorRefused -> AddRecordResponse:
    var now = c.core.ops.unix_now()
    var groups = held_in(c)
    var record = record_of(request, by, now, c.core.ops.record_window(), groups)
    var hosts = enrolled_hosts_of(enrolled)
    var held = host_held(enrolled, record.host_id)
    var audit = AuditEntry.of(by, String(ACTION_RECORD_ADD))
    audit.node_id = Optional[String](record.host_id.copy())
    audit.reason = Optional[String](describe(record))
    var refusal = 0
    var is_enrolled = False
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        refusal = refused_beside(open.state.inventory, record)
        if refusal != 0:
            c.core.ops.abandon(open^)
        else:
            insert_sorted(open.state.inventory, record.copy())
            is_enrolled = is_enrolled_in(open.state.inventory, hosts, record.host_id)
            done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if refusal != 0:
        raise OperatorRefused(refusal)
    if failure:
        raise ops_refusal(failure.take(), _E.ENROLLMENT_REFUSAL_STORE_FAILED, _E.ENROLLMENT_REFUSAL_AUDIT_UNAVAILABLE)
    var shown = record_proto(record, is_enrolled, held, now, Bool(groups))
    installed_memories(baselines).fill(shown)
    return AddRecordResponse(Optional[ProtoRecord](shown^), Optional[ProtoEntry](entry_proto(done.take())))


def is_enrolled_in(records: List[InventoryRecord], hosts: List[EnrolledHost], host_id: String) -> Bool:
    """Whether a host of `hosts` is enrolled against the record of `host_id` among `records`."""
    var found = RecordIndex(records).enrolled(hosts)
    for i in range(len(found)):
        if found[i] == host_id:
            return True
    return False


def add_record[B: Backend, S: Seams, E: EnrolledHosts, M: Baselines](
    c: Coordinator[B], mut seams: S, mut enrolled: E, mut baselines: M, caller: Caller, request: AddRecordRequest
) raises OperatorRefused -> AddRecordResponse:
    """`Enrollment.AddRecord`: records a server the operator built, before it first boots. Under the ops file's lock: a record
    for the host id is refused, and so is a MAC or a serial another record holds, and a record past `MAX_RECORDS`. From a
    coordinator that holds host groups the group it names must be one held, checked and written under the fleet's lock, which
    `HostGroups.Remove` checks the records under. A record that names a group or a role is added with its approval window
    (`RecordWindow.end`), and the pending requests that match it are tried once it is kept (`approve_waiting`). The answer's
    record is as added, `enrolled` when a host already enrolled matches it, and no other record, and says what the enrollment
    store holds for its host id (`host_held`).

    Refusals: `unauthorized`, `forbidden`, `invalid_host_id`, `invalid_role` (also a role beside a `host_group` that is another
    name), `unknown_host_group`, `invalid_request` (a MAC, the serial, the notes, more than `MAX_DATA_MACS` data MACs, a data
    MAC that is also the BMC MAC, neither a data MAC nor a serial, or a platform that is not a Linux one), `invalid_window`,
    `record_exists`, `record_conflict`, `capacity`, `store_failed` (also when the enrolled hosts, or what the store holds for the
    host id, cannot be read: nothing is written then)."""
    var by = operator_for(caller)
    c.core.lock_fleet(seams)
    var failure = Optional[OperatorRefused]()
    var answer = Optional[AddRecordResponse]()
    try:
        answer = Optional[AddRecordResponse](_add_locked(c, enrolled, baselines, by, request))
    except e:
        failure = Optional[OperatorRefused](e^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    var response = answer.take()
    approve_waiting(c, seams, enrolled, request_host_id(response))
    return response^


def request_host_id(response: AddRecordResponse) -> String:
    """The host id of the record an answer holds."""
    if response.record:
        return response.record.value().host_id.copy()
    return String()


def approve_waiting[B: Backend, S: Seams, E: EnrolledHosts](
    c: Coordinator[B], mut seams: S, mut enrolled: E, host_id: String
):
    """Tries the pending requests that match the record of `host_id` against the records as they are now: the daemon posts its
    request once and then only polls, so a record entered after the machine booted approves it here. Without enrollment there
    is none to try."""
    if not enrolled.has_enrollment():
        return
    # Under the lock `HostGroups.Remove` checks the records under: the record's group is not removed while it approves.
    c.core.lock_fleet(seams)
    var records = c.core.ops.state().inventory.copy()
    enrolled.approve_matching(host_id, records)
    c.core.unlock_fleet()


def list_records[B: Backend, E: EnrolledHosts, M: Baselines](
    c: Coordinator[B], enrolled: E, mut baselines: M, caller: Caller, request: ListRecordsRequest
) raises OperatorRefused -> ListRecordsResponse:
    """`Enrollment.ListRecords`: the records by host id, after the host id `page_token` names, at most `limit` (`MAX_PAGE` for 0
    or above it), each `enrolled` (and naming the host, `enrolled_host_id`) when a host is enrolled against it; with `enrolled`
    set, only the records whose `enrolled` is that. Each record of the page says what the enrollment store holds for its host id
    (`host_held`), read after the page is chosen, and where its approval window stands at the time of the call (`state`). Changes
    nothing.

    Refusals: `unauthorized`, `forbidden`, `invalid_request` (a page token that is no host id), `store_failed` (the enrolled
    hosts, or what the store holds for a host id of the page, cannot be read)."""
    _ = operator_for(caller)
    var after = Optional[String]()
    if request.page_token != "":
        try:
            after = Optional[String](HostId.parse(request.page_token).as_str())
        except _:
            raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var size = page_size(request.limit)
    var hosts = enrolled_hosts_of(enrolled)
    var now = c.core.ops.unix_now()
    var by_group = c.core.in_group_mode()
    var memories = installed_memories(baselines)
    var inventory = c.core.ops.state().inventory.copy()
    var index = RecordIndex(inventory)
    var by_host = index.enrolled_as(hosts)
    var records = List[ProtoRecord]()
    var more = False
    for i in range(len(inventory)):
        if after and not (inventory[i].host_id > after.value()):
            continue
        var host = by_host.get(inventory[i].host_id)
        var shown = record_proto(inventory[i], Bool(host), HostHeld.HOST_HELD_UNSPECIFIED, now, by_group)
        if host:
            shown.enrolled_host_id = host.value().copy()
        if request.enrolled:
            var wanted: Bool = request.enrolled.value()
            if shown.enrolled != wanted:
                continue
        if len(records) == size:
            more = True
            break
        records.append(shown^)
    for i in range(len(records)):
        var held = host_held(enrolled, records[i].host_id)
        records[i].host_held = HostHeld(held)
        memories.fill(records[i])
    var next_page_token = String()
    if more and len(records) > 0:
        next_page_token = records[len(records) - 1].host_id.copy()
    return ListRecordsResponse(records^, next_page_token^)


def remove_record[B: Backend](
    c: Coordinator[B], caller: Caller, request: RemoveRecordRequest
) raises OperatorRefused -> RemoveRecordResponse:
    """`Enrollment.RemoveRecord`: removes the record of a host id. A host enrolled under it keeps its certificate; a pending
    request it matched shows unmatched.

    Refusals: `unauthorized`, `forbidden`, `invalid_host_id`, `invalid_request` (the reason), `no_record`, `store_failed`."""
    var by = operator_for(caller)
    var host_id: String
    try:
        host_id = HostId.parse(request.host_id).as_str()
    except _:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_HOST_ID)
    var why = valid_reason(request.reason)
    if not why:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var audit = AuditEntry.of(by, String(ACTION_RECORD_REMOVE))
    audit.node_id = Optional[String](host_id.copy())
    audit.reason = why.copy()
    var missing = False
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var kept = List[InventoryRecord]()
        for i in range(len(open.state.inventory)):
            if open.state.inventory[i].host_id != host_id:
                kept.append(open.state.inventory[i].copy())
        if len(kept) == len(open.state.inventory):
            missing = True
            c.core.ops.abandon(open^)
        else:
            open.state.inventory = kept^
            done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if missing:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_NO_RECORD)
    if failure:
        raise ops_refusal(failure.take(), _E.ENROLLMENT_REFUSAL_STORE_FAILED, _E.ENROLLMENT_REFUSAL_AUDIT_UNAVAILABLE)
    return RemoveRecordResponse(Optional[ProtoEntry](entry_proto(done.take())))
