# =============================================================================
# inventory_record.mojo -- the record an `Enrollment.AddRecord` request asks for, checked field by field.
# =============================================================================
#
# The port of `record_of`, `macs_of`, `mac`, `record_platform` of crates/hostkeeper-coordinator/src/inventory.rs, and of
# `held_in` and `group_in` of enrollment/groups.rs (the group a record names, checked against the groups the coordinator holds),
# which the enrollment of step H10 reads from here too. Each refusal is the number of a value of `EnrollmentRefusal`
# (`OperatorRefused`).
#
# Differences from the Rust: the groups a coordinator holds are the list of their names (none for a coordinator that holds no
# group: it places no host by group).
# =============================================================================

from hostkeeper_config.platform import Platform

from hostkeeper_coordinator_store.audit import AuditBy
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_coordinator_store.inventory_window import InvalidWindow, RecordWindow

from hostkeeper_proto.enrollment import AddRecordRequest, EnrollmentRefusal
from hostkeeper_wire import HostId
from hostkeeper_wire.names import RoleName

from hostkeeper_coordinator_groups.claims import mac_text, sorted_unique
from hostkeeper_coordinator_groups.inventory_match import MAX_DATA_MACS, is_serial, valid_notes
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused

comptime _E = EnrollmentRefusal


def group_in(host_group: String, role: String, held: List[String]) raises OperatorRefused -> String:
    """The host group a request names by `host_group`, or else by `role`, checked against `held`, the groups the coordinator
    holds: empty when it names neither. Refused `invalid_role` when the role breaks the grammar of a name or is another name
    than `host_group`, and `unknown_host_group` when the name is no group of `held`."""
    var named: String
    if host_group == "":
        if role == "":
            return String()
        try:
            named = GroupName.parse(role).as_str()
        except _:
            raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_ROLE)
    elif role != "" and role != host_group:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_ROLE)
    else:
        try:
            named = GroupName.parse(host_group).as_str()
        except _:
            raise OperatorRefused(_E.ENROLLMENT_REFUSAL_UNKNOWN_HOST_GROUP)
    for i in range(len(held)):
        if held[i] == named:
            return named^
    raise OperatorRefused(_E.ENROLLMENT_REFUSAL_UNKNOWN_HOST_GROUP)


def record_platform(number: Int) raises OperatorRefused -> Optional[Platform]:
    """The platform a record may state, from `AddRecordRequest.platform`'s number: none for `PLATFORM_UNSPECIFIED`, a Linux
    platform for its value; any other (a Mac's platform, which is not installed by network boot, or a number this release does
    not know) is refused `invalid_request`."""
    if number == 0:
        return Optional[Platform]()
    if number == 1:
        return Optional[Platform](Platform.LINUX_X86_64)
    if number == 2:
        return Optional[Platform](Platform.LINUX_ARM64)
    raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_REQUEST)


def _mac(text: String) raises OperatorRefused -> String:
    """`text` as a MAC in its one spelling."""
    var mac = mac_text(text)
    if not mac:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    return mac.take()


struct Macs(Copyable, Movable):
    """The MACs of a record: the data MACs and the BMC MAC."""

    var data: List[String]
    var bmc: String

    def __init__(out self, var data: List[String], var bmc: String):
        self.data = data^
        self.bmc = bmc^


def macs_of(data_macs: List[String], bmc_mac: String) raises OperatorRefused -> Macs:
    """The data MACs and the BMC MAC a request gives, each in its one spelling, the data MACs sorted and without repeats;
    `invalid_request` for a text that is no MAC, more than `MAX_DATA_MACS` data MACs, or a data MAC that is also the BMC MAC."""
    var data = List[String]()
    for i in range(len(data_macs)):
        data.append(_mac(data_macs[i]))
    data = sorted_unique(data^)
    var bmc = String()
    if bmc_mac != "":
        bmc = _mac(bmc_mac)
    if len(data) > MAX_DATA_MACS:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    for i in range(len(data)):
        if data[i] == bmc:
            raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    return Macs(data^, bmc^)


def notes_of(text: String) raises OperatorRefused -> String:
    """The notes a request gives, trimmed: empty for none, `invalid_request` for notes that break their rule."""
    var trimmed = String(text.strip())
    if trimmed == "":
        return String()
    var notes = valid_notes(trimmed)
    if not notes:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    return notes.take()


def record_of[A: AuditBy](
    request: AddRecordRequest, by: A, at_unix: UInt64, window: RecordWindow, held: Optional[List[String]]
) raises OperatorRefused -> InventoryRecord:
    """The record `request` asks for, by `by` at `at_unix`, checked field by field, with the window `window` gives it. With
    `held`, the host groups the coordinator holds, the record names one of them, or none; without, a role or none."""
    # A coordinator that holds no group refuses a group first, as it did before groups.
    if not held and request.host_group != "":
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_UNKNOWN_HOST_GROUP)
    var host_id: String
    try:
        host_id = HostId.parse(request.host_id).as_str()
    except _:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_HOST_ID)
    var role = String()
    var host_group = String()
    if held:
        var group = group_in(request.host_group, request.role, held.value())
        role = group.copy()
        host_group = group^
    elif request.role != "":
        try:
            role = RoleName.parse(request.role).as_str()
        except _:
            raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_ROLE)
    var macs = macs_of(request.data_macs, request.bmc_mac)
    var serial = String(request.serial.strip())
    var platform = record_platform(request.platform.value)
    var notes = notes_of(request.notes)
    var identified = len(macs.data) > 0 or serial != ""
    if not identified or (serial != "" and not is_serial(serial)):
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    var approve_until = UInt64(0)
    try:
        approve_until = window.end(request.approve_until_unix, request.approve_for_secs, role != "", at_unix)
    except _:
        raise OperatorRefused(_E.ENROLLMENT_REFUSAL_INVALID_WINDOW)
    return InventoryRecord(
        host_id^, role^, host_group^, macs.data.copy(), macs.bmc.copy(), serial^, notes^, by.by_name(), at_unix,
        approve_until, Optional[RecordUse](), platform^,
    )
