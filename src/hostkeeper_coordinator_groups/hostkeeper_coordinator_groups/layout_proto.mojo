# =============================================================================
# layout_proto.mojo -- the layout as `hostkeeper.operator.v1` says it, and the refusals of its calls.
# =============================================================================
#
# The conversions of crates/hostkeeper-coordinator/src/operator_layout.rs (`row_proto`, `rack_proto`, `sled_proto`,
# `device_proto`, `subject_proto`, `placement_proto`, `subject_of`), the mapping of a `LayoutError` to a `LayoutRefusal`
# (`From<LayoutError> for Refusal`), the audit actions of the calls and the audit entry of a write. The calls themselves are
# operator_layout.mojo's.
#
# Differences from the Rust: a refusal is raised as a `LayoutRefused`, which holds the `LayoutRefusal` the call answers.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_proto.layout import (
    LayoutPlacement,
    LayoutRack,
    LayoutRefusal,
    LayoutRow,
    LayoutSled,
    LayoutSubject,
    LayoutSubjectKind,
    NetworkDevice,
    NetworkRole,
)

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.audit_actions import about
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.layout_device import Device, Segment
from hostkeeper_coordinator_store.layout_sled import Sled, SledItem
from hostkeeper_coordinator_store.layout_types import Kind, Rack, Row, Subject

from hostkeeper_coordinator_fleet.caller import Operator, optional_reason

from hostkeeper_coordinator_groups.sled_edit import address, sled_address, sled_number

comptime DEFAULT_REASON: StaticString = "layout edit"
"""The reason of a write that names none."""

comptime LAYOUT_NAME_PUT: StaticString = "layout_name_put"
"""The audit action of `PutName`."""
comptime LAYOUT_ROW_ADD: StaticString = "layout_row_add"
"""The audit action of `AddRow`."""
comptime LAYOUT_ROW_REMOVE: StaticString = "layout_row_remove"
"""The audit action of `RemoveRow`."""
comptime LAYOUT_RACK_PUT: StaticString = "layout_rack_put"
"""The audit action of `PutRack`."""
comptime LAYOUT_RACK_REMOVE: StaticString = "layout_rack_remove"
"""The audit action of `RemoveRack`."""
comptime LAYOUT_PLACE: StaticString = "layout_place"
"""The audit action of `Place`, and of an enrollment's approval that places the host."""
comptime LAYOUT_UNPLACE: StaticString = "layout_unplace"
"""The audit action of `Unplace`."""
comptime LAYOUT_DEVICE_PUT: StaticString = "layout_device_put"
"""The audit action of a network device added or replaced."""
comptime LAYOUT_DEVICE_REMOVE: StaticString = "layout_device_remove"
"""The audit action of a network device removed."""
comptime LAYOUT_SLED_PUT: StaticString = "layout_sled_put"
"""The audit action of a sled added, moved or resized."""
comptime LAYOUT_SLED_REMOVE: StaticString = "layout_sled_remove"
"""The audit action of a sled removed."""

comptime DEFAULT_HEIGHT_U: UInt32 = 42
"""The height a new rack stands at when the request names none: 42 U."""


struct LayoutRefused(Copyable, Movable, Writable):
    """Why a `Layout` call refused."""

    var refusal: LayoutRefusal

    def __init__(out self, refusal: LayoutRefusal):
        self.refusal = refusal

    def __init__(out self, number: Int):
        self.refusal = LayoutRefusal(number)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("layout refusal ", self.refusal.value)


def invalid_request() -> LayoutRefused:
    """The refusal `invalid_request`."""
    return LayoutRefused(LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)


def layout_refusal(why: LayoutError) -> LayoutRefusal:
    """The refusal that says `why` (`From<LayoutError> for Refusal`): a change that was not written is `store_failed` and is
    logged."""
    var k = why.kind
    if k == LayoutError.INVALID:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_INVALID_REQUEST)
    if k == LayoutError.NAME_TAKEN:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_NAME_TAKEN)
    if k == LayoutError.UNKNOWN_ROW:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_ROW)
    if k == LayoutError.UNKNOWN_RACK:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_RACK)
    if k == LayoutError.UNKNOWN_PLACEMENT:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_PLACEMENT)
    if k == LayoutError.UNKNOWN_DEVICE:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_DEVICE)
    if k == LayoutError.UNKNOWN_SLED:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_UNKNOWN_SLED)
    if k == LayoutError.IN_USE or k == LayoutError.SLED_IN_USE:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_IN_USE)
    if k == LayoutError.OVERLAP or k == LayoutError.SLOT_TAKEN:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_OVERLAP)
    if k == LayoutError.OUT_OF_RACK:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_OUT_OF_RACK)
    if k == LayoutError.CAPACITY:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_CAPACITY)
    error["a change of the layout was not written: nothing changed", "hostkeeper_coordinator_groups.layout_proto"](
        Field("why", ArgStr(String(why)))
    )
    return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_STORE_FAILED)


def ops_refusal(why: OpsError) -> LayoutRefusal:
    """The refusal for an audit line that could not be written: `audit_unavailable` when it could not be appended,
    `store_failed` for any other failure."""
    error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_groups.layout_proto"](
        Field("why", ArgStr(String(why)))
    )
    if why.kind == OpsError.AUDIT_UNAVAILABLE:
        return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_AUDIT_UNAVAILABLE)
    return LayoutRefusal(LayoutRefusal.LAYOUT_REFUSAL_STORE_FAILED)


def place_entry[B: AuditBy](by: B, key: String) -> AuditEntry:
    """The `layout_place` audit entry an approval's placement of the subject with `key` writes."""
    var entry = about(by, String(LAYOUT_PLACE), key)
    entry.reason = Optional[String](String("approval"))
    return entry^


def layout_entry(by: Operator, action: String, subject: String, reason: String) raises LayoutRefused -> AuditEntry:
    """The audit entry of `action` by `by` about `subject` for the request's `reason`: `invalid_request` for a reason that is
    no reason, the default reason for none."""
    var given = optional_reason(reason)
    if not given.valid:
        raise invalid_request()
    var entry = about(by, action, subject)
    if given.reason:
        entry.reason = given.reason.copy()
    else:
        entry.reason = Optional[String](String(DEFAULT_REASON))
    return entry^


def row_proto(row: Row) -> LayoutRow:
    return LayoutRow(id=row.id.copy(), number=row.number)


def rack_proto(rack: Rack) -> LayoutRack:
    return LayoutRack(id=rack.id.copy(), row=rack.row.copy(), height_u=rack.height_u, number=rack.number)


def sled_proto(layout: Layout, sled: Sled) -> LayoutSled:
    """The sled as `layout` holds it: its number and address are computed from the layout."""
    var number = sled_number(layout, sled.id)
    return LayoutSled(
        id=sled.id.copy(),
        rack=sled.rack.copy(),
        number=number.or_else(0),
        u=sled.u,
        height_u=sled.height_u,
        label=sled.label.copy(),
        address=sled_address(layout, sled.id).or_else(String()),
        slots=sled.slots,
    )


def role_proto(role: Segment) -> NetworkRole:
    if role == Segment.BMC:
        return NetworkRole(NetworkRole.NETWORK_ROLE_BMC)
    return NetworkRole(NetworkRole.NETWORK_ROLE_DATA)


def device_proto(device: Device) -> NetworkDevice:
    return NetworkDevice(
        id=device.id.copy(),
        name=device.name.copy(),
        role=role_proto(device.role),
        console_host=device.console_host.copy(),
        console_device=device.console_device.copy(),
        management_mac=device.management_mac.copy(),
        notes=device.notes.copy(),
    )


def subject_proto(subject: Subject) -> LayoutSubject:
    var kind = LayoutSubjectKind(LayoutSubjectKind.LAYOUT_SUBJECT_KIND_INVENTORY)
    if subject.kind == Kind.HOST:
        kind = LayoutSubjectKind(LayoutSubjectKind.LAYOUT_SUBJECT_KIND_HOST)
    return LayoutSubject(kind=kind, id=subject.id.copy())


def placement_proto(layout: Layout, item: SledItem, sled: Sled) -> LayoutPlacement:
    """A subject on a slot of `sled`: `sled` and `slot`, and the sled's rack, U and height too, for a client that predates
    sleds."""
    return LayoutPlacement(
        subject=Optional[LayoutSubject](subject_proto(item.subject)),
        rack=sled.rack.copy(),
        height_u=sled.height_u,
        u=sled.u,
        sled=item.sled.copy(),
        slot=item.slot,
        address=address(layout, item.sled, item.slot).or_else(String()),
    )


def subject_of(subject: Optional[LayoutSubject]) raises LayoutRefused -> Subject:
    """The subject `subject` names: `invalid_request` for none, or a kind that is neither."""
    if not subject:
        raise invalid_request()
    var named = subject.value().kind.value
    if named == LayoutSubjectKind.LAYOUT_SUBJECT_KIND_HOST:
        return Subject(Kind.HOST, subject.value().id)
    if named == LayoutSubjectKind.LAYOUT_SUBJECT_KIND_INVENTORY:
        return Subject(Kind.INVENTORY, subject.value().id)
    raise invalid_request()
