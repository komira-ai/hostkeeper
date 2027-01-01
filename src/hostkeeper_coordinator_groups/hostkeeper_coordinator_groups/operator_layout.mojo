# =============================================================================
# operator_layout.mojo -- `Layout` of `hostkeeper.operator.v1`: the lab's layout, as plain functions over its messages.
# =============================================================================
#
# The port of `impl Coordinator` of crates/hostkeeper-coordinator/src/operator_layout.rs (the conversions, the refusals and the
# audit actions are layout_proto.mojo's): the lab's layout the store keeps (layout_store.mojo), the calls `layout_get`,
# `layout_put_name`, `layout_add_row`, `layout_remove_row`, `layout_put_rack`, `layout_remove_rack`, `layout_place`,
# `layout_unplace`, `layout_put_device`, `layout_remove_device`, `layout_put_sled` and `layout_remove_sled`.
#
# Every call takes the operator token only: a valid CI token is `forbidden`, and no credential `unauthorized`, before the
# request is looked at. `layout_get` changes nothing. A write is judged first, on the layout as it is, so that a call that would
# be refused writes nothing and no audit line; then audited (a call whose audit line cannot be written changes nothing:
# `audit_unavailable`); then made under the store's own lock, which judges it again. A change the store then cannot write is
# `store_failed` and leaves the audit entry that was written before it.
#
# The audit entry of a write is `layout_name_put`, `layout_row_add`, `layout_row_remove`, `layout_rack_put`,
# `layout_rack_remove`, `layout_place`, `layout_unplace`, `layout_device_put`, `layout_device_remove`, `layout_sled_put` or
# `layout_sled_remove`, about the id of the row, rack, device or sled, or the subject's key, with the operator's reason, or
# "layout edit" when there is none.
#
# Differences from the Rust:
# - a call is a free function over the `Coordinator`, and its refusal is raised as a `LayoutRefused`;
# - the closure `change_layout` takes is a struct of the `LayoutEdit` trait that keeps what the call answers (the row, the rack,
#   the place as made): the store judges it again under its lock, and the answer is the one of that last run.
# =============================================================================

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.layout import (
    AddLayoutRowRequest,
    AddLayoutRowResponse,
    GetLayoutRequest,
    GetLayoutResponse,
    LayoutPlacement,
    LayoutRack,
    LayoutRefusal,
    LayoutRow,
    LayoutSled,
    NetworkDevice,
    NetworkRole,
    PlaceLayoutRequest,
    PlaceLayoutResponse,
    PutLayoutDeviceRequest,
    PutLayoutDeviceResponse,
    PutLayoutNameRequest,
    PutLayoutNameResponse,
    PutLayoutRackRequest,
    PutLayoutRackResponse,
    PutLayoutSledRequest,
    PutLayoutSledResponse,
    RemoveLayoutDeviceRequest,
    RemoveLayoutDeviceResponse,
    RemoveLayoutRackRequest,
    RemoveLayoutRackResponse,
    RemoveLayoutRowRequest,
    RemoveLayoutRowResponse,
    RemoveLayoutSledRequest,
    RemoveLayoutSledResponse,
    UnplaceLayoutRequest,
    UnplaceLayoutResponse,
)

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.layout_device import Device, Segment
from hostkeeper_coordinator_store.layout_types import Placement, Subject
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, refusal_of

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.device_edit import with_device, without_device
from hostkeeper_coordinator_groups.layout_edit import with_name, with_next_row, with_rack, without_rack, without_row
from hostkeeper_coordinator_groups.layout_proto import (
    DEFAULT_HEIGHT_U,
    LAYOUT_DEVICE_PUT,
    LAYOUT_DEVICE_REMOVE,
    LAYOUT_NAME_PUT,
    LAYOUT_PLACE,
    LAYOUT_RACK_PUT,
    LAYOUT_RACK_REMOVE,
    LAYOUT_ROW_ADD,
    LAYOUT_ROW_REMOVE,
    LAYOUT_SLED_PUT,
    LAYOUT_SLED_REMOVE,
    LAYOUT_UNPLACE,
    LayoutRefused,
    device_proto,
    invalid_request,
    layout_entry,
    layout_refusal,
    ops_refusal,
    placement_proto,
    rack_proto,
    row_proto,
    sled_proto,
    subject_of,
)
from hostkeeper_coordinator_groups.layout_store import LayoutEdit
from hostkeeper_coordinator_groups.sled_edit import (
    placements,
    with_placement,
    with_sled,
    with_sled_placement,
    without_placement,
    without_sled,
)


def placement_of(subject: Subject, rack: String, u: UInt32, height_u: UInt32) -> Placement:
    """The placement of `subject` on a new one-slot sled in `rack`, from its lowest U `u`, `height_u` high."""
    return Placement(subject, rack, u, height_u)


def _operator(caller: Caller) raises LayoutRefused -> Operator:
    """The operator the call is made by: `forbidden` for a CI token, `unauthorized` for none."""
    try:
        return caller.operator()
    except denied:
        raise LayoutRefused(refusal_of[LayoutRefusal](denied))


def change_layout[B: Backend, E: LayoutEdit](
    c: Coordinator[B], var entry: AuditEntry, mut edit: E
) raises LayoutRefused -> ProtoEntry:
    """Makes the change `edit` of the layout, audited as `entry` first, and answers the entry as numbered; what the change
    found is in `edit`."""
    try:
        _ = edit.apply(c.layout.snapshot())
    except why:
        raise LayoutRefused(layout_refusal(why))
    var numbered: AuditEntry
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        numbered = c.core.ops.land(open^, entry^)
    except why:
        raise LayoutRefused(ops_refusal(why))
    try:
        c.layout.change(edit)
    except why:
        raise LayoutRefused(layout_refusal(why))
    return entry_proto(numbered)


# ---- the edits: what each call makes of the layout and keeps of what it made ------------------


struct _NameEdit(LayoutEdit):
    var name: String

    def __init__(out self, name: String):
        self.name = name.copy()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        return with_name(held, self.name)


struct _AddRowEdit(LayoutEdit):
    var row: Optional[LayoutRow]

    def __init__(out self):
        self.row = Optional[LayoutRow]()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        var made = with_next_row(held)
        self.row = Optional[LayoutRow](row_proto(made.kept))
        return made.layout.copy()


struct _RemoveRowEdit(LayoutEdit):
    var id: String

    def __init__(out self, id: String):
        self.id = id.copy()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        return without_row(held, self.id)


struct _PutRackEdit(LayoutEdit):
    var id: String
    var row: String
    var height_u: UInt32
    var rack: Optional[LayoutRack]

    def __init__(out self, id: String, row: String, height_u: UInt32):
        self.id = id.copy()
        self.row = row.copy()
        self.height_u = height_u
        self.rack = Optional[LayoutRack]()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        var made = with_rack(held, self.id, self.row, self.height_u)
        self.rack = Optional[LayoutRack](rack_proto(made.kept))
        return made.layout.copy()


struct _RemoveRackEdit(LayoutEdit):
    var id: String

    def __init__(out self, id: String):
        self.id = id.copy()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        return without_rack(held, self.id)


struct _PlaceEdit(LayoutEdit):
    var subject: Subject
    var rack: String
    var u: UInt32
    var height_u: UInt32
    var sled: String
    var slot: Optional[UInt32]
    var placement: Optional[LayoutPlacement]

    def __init__(
        out self,
        subject: Subject,
        rack: String,
        u: UInt32,
        height_u: UInt32,
        sled: String,
        slot: Optional[UInt32],
    ):
        self.subject = subject.copy()
        self.rack = rack.copy()
        self.u = u
        self.height_u = height_u
        self.sled = sled.copy()
        self.slot = slot
        self.placement = Optional[LayoutPlacement]()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        if self.sled.byte_length() == 0:
            var made = with_placement(held, placement_of(self.subject, self.rack, self.u, self.height_u))
            self.placement = Optional[LayoutPlacement](placement_proto(made.layout, made.kept.item, made.kept.sled))
            return made.layout.copy()
        var made = with_sled_placement(held, self.subject, self.sled, self.slot)
        self.placement = Optional[LayoutPlacement](placement_proto(made.layout, made.kept.item, made.kept.sled))
        return made.layout.copy()


struct _UnplaceEdit(LayoutEdit):
    var subject: Subject

    def __init__(out self, subject: Subject):
        self.subject = subject.copy()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        return without_placement(held, self.subject)


struct _PutDeviceEdit(LayoutEdit):
    var id: String
    var device: Device
    var kept: Optional[NetworkDevice]

    def __init__(out self, id: String, device: Device):
        self.id = id.copy()
        self.device = device.copy()
        self.kept = Optional[NetworkDevice]()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        var made = with_device(held, self.id, self.device.copy())
        self.kept = Optional[NetworkDevice](device_proto(made.kept))
        return made.layout.copy()


struct _RemoveDeviceEdit(LayoutEdit):
    var id: String

    def __init__(out self, id: String):
        self.id = id.copy()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        return without_device(held, self.id)


struct _PutSledEdit(LayoutEdit):
    var id: String
    var rack: String
    var u: UInt32
    var height_u: UInt32
    var slots: UInt32
    var label: String
    var sled: Optional[LayoutSled]

    def __init__(out self, id: String, rack: String, u: UInt32, height_u: UInt32, slots: UInt32, label: String):
        self.id = id.copy()
        self.rack = rack.copy()
        self.u = u
        self.height_u = height_u
        self.slots = slots
        self.label = label.copy()
        self.sled = Optional[LayoutSled]()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        var slots = self.slots
        if slots == 0:
            # No slot count: a sled that is there keeps its own, a new one has one.
            slots = 1
            var kept = held.sleds.get(self.id)
            if kept:
                slots = kept.value().slots
        var made = with_sled(held, self.id, self.rack, self.u, self.height_u, slots, self.label)
        self.sled = Optional[LayoutSled](sled_proto(made.layout, made.kept))
        return made.layout.copy()


struct _RemoveSledEdit(LayoutEdit):
    var id: String

    def __init__(out self, id: String):
        self.id = id.copy()

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        return without_sled(held, self.id)


# ---- the calls --------------------------------------------------------------------------------


def layout_get[B: Backend](c: Coordinator[B], caller: Caller, request: GetLayoutRequest) raises LayoutRefused -> GetLayoutResponse:
    """`Layout.Get`: the whole layout. Changes nothing. Refused: `unauthorized`, `forbidden`."""
    _ = _operator(caller)
    var layout = c.layout.snapshot()
    var rows = List[LayoutRow]()
    var row_list = layout.row_list()
    for i in range(len(row_list)):
        rows.append(row_proto(row_list[i]))
    var racks = List[LayoutRack]()
    var rack_list = layout.rack_list()
    for i in range(len(rack_list)):
        racks.append(rack_proto(rack_list[i]))
    var placed = List[LayoutPlacement]()
    var held = placements(layout)
    for i in range(len(held)):
        placed.append(placement_proto(layout, held[i].item, held[i].sled))
    var devices = List[NetworkDevice]()
    var device_list = layout.device_list()
    for i in range(len(device_list)):
        devices.append(device_proto(device_list[i]))
    var sleds = List[LayoutSled]()
    var sled_list = layout.sled_list()
    for i in range(len(sled_list)):
        sleds.append(sled_proto(layout, sled_list[i]))
    return GetLayoutResponse(
        rows=rows^, racks=racks^, placements=placed^, name=layout.name.copy(), devices=devices^, sleds=sleds^
    )


def layout_put_name[B: Backend](
    c: Coordinator[B], caller: Caller, request: PutLayoutNameRequest
) raises LayoutRefused -> PutLayoutNameResponse:
    """`Layout.PutName`: names the cluster. Refused: `unauthorized`, `forbidden`, `invalid_request`, `store_failed`,
    `audit_unavailable`."""
    var by = _operator(caller)
    var entry = layout_entry(by, String(LAYOUT_NAME_PUT), request.name, request.reason)
    var edit = _NameEdit(request.name)
    var numbered = change_layout(c, entry^, edit)
    return PutLayoutNameResponse(name=request.name.copy(), entry=Optional[ProtoEntry](numbered^))


def layout_add_row[B: Backend](
    c: Coordinator[B], caller: Caller, request: AddLayoutRowRequest
) raises LayoutRefused -> AddLayoutRowResponse:
    """`Layout.AddRow`: adds the next row. Refused: `unauthorized`, `forbidden`, `invalid_request`, `capacity`,
    `store_failed`, `audit_unavailable`."""
    var by = _operator(caller)
    var entry = layout_entry(by, String(LAYOUT_ROW_ADD), String("row"), request.reason)
    var edit = _AddRowEdit()
    var numbered = change_layout(c, entry^, edit)
    return AddLayoutRowResponse(row=edit.row.copy(), entry=Optional[ProtoEntry](numbered^))


def layout_remove_row[B: Backend](
    c: Coordinator[B], caller: Caller, request: RemoveLayoutRowRequest
) raises LayoutRefused -> RemoveLayoutRowResponse:
    """`Layout.RemoveRow`: removes a row that holds no rack. Refused: `unauthorized`, `forbidden`, `invalid_request`,
    `unknown_row`, `in_use`, `store_failed`, `audit_unavailable`."""
    var by = _operator(caller)
    var entry = layout_entry(by, String(LAYOUT_ROW_REMOVE), request.id, request.reason)
    var edit = _RemoveRowEdit(request.id)
    var numbered = change_layout(c, entry^, edit)
    return RemoveLayoutRowResponse(entry=Optional[ProtoEntry](numbered^))


def layout_put_rack[B: Backend](
    c: Coordinator[B], caller: Caller, request: PutLayoutRackRequest
) raises LayoutRefused -> PutLayoutRackResponse:
    """`Layout.PutRack`: adds a rack to a row, or resizes or moves one. Refused: `unauthorized`, `forbidden`,
    `invalid_request`, `unknown_rack`, `unknown_row`, `out_of_rack`, `overlap`, `capacity`, `store_failed`,
    `audit_unavailable`."""
    var by = _operator(caller)
    var about = String("rack")
    if request.id.byte_length() > 0:
        about = request.id.copy()
    var entry = layout_entry(by, String(LAYOUT_RACK_PUT), about, request.reason)
    var height_u = request.height_u
    if height_u == 0 and request.id.byte_length() == 0:
        height_u = DEFAULT_HEIGHT_U
    var edit = _PutRackEdit(request.id, request.row, height_u)
    var numbered = change_layout(c, entry^, edit)
    return PutLayoutRackResponse(rack=edit.rack.copy(), entry=Optional[ProtoEntry](numbered^))


def layout_remove_rack[B: Backend](
    c: Coordinator[B], caller: Caller, request: RemoveLayoutRackRequest
) raises LayoutRefused -> RemoveLayoutRackResponse:
    """`Layout.RemoveRack`: removes a rack that holds no placement. Refused: `unauthorized`, `forbidden`,
    `invalid_request`, `unknown_rack`, `in_use`, `store_failed`, `audit_unavailable`."""
    var by = _operator(caller)
    var entry = layout_entry(by, String(LAYOUT_RACK_REMOVE), request.id, request.reason)
    var edit = _RemoveRackEdit(request.id)
    var numbered = change_layout(c, entry^, edit)
    return RemoveLayoutRackResponse(entry=Optional[ProtoEntry](numbered^))


def layout_place[B: Backend](
    c: Coordinator[B], caller: Caller, request: PlaceLayoutRequest
) raises LayoutRefused -> PlaceLayoutResponse:
    """`Place` of `Layout`: puts a subject on a slot of a sled, or on a new one-slot sled at a U of a rack, or moves it
    there. Refused: `unauthorized`, `forbidden`, `invalid_request`, `unknown_rack`, `unknown_sled`, `out_of_rack`,
    `overlap`, `capacity`, `store_failed`, `audit_unavailable`."""
    var by = _operator(caller)
    var subject = subject_of(request.subject.copy())
    var entry = layout_entry(by, String(LAYOUT_PLACE), subject.key(), request.reason)
    var by_rack = request.rack.byte_length() > 0 or request.u != 0 or request.height_u != 0
    if request.sled.byte_length() == 0:
        if request.slot:
            raise invalid_request()
    elif by_rack:
        raise invalid_request()
    var edit = _PlaceEdit(subject, request.rack, request.u, request.height_u, request.sled, request.slot)
    var numbered = change_layout(c, entry^, edit)
    return PlaceLayoutResponse(placement=edit.placement.copy(), entry=Optional[ProtoEntry](numbered^))


def layout_unplace[B: Backend](
    c: Coordinator[B], caller: Caller, request: UnplaceLayoutRequest
) raises LayoutRefused -> UnplaceLayoutResponse:
    """`Layout.Unplace`: takes a subject off its sled. Refused: `unauthorized`, `forbidden`, `invalid_request`,
    `unknown_placement`, `store_failed`, `audit_unavailable`."""
    var by = _operator(caller)
    var subject = subject_of(request.subject.copy())
    var entry = layout_entry(by, String(LAYOUT_UNPLACE), subject.key(), request.reason)
    var edit = _UnplaceEdit(subject)
    var numbered = change_layout(c, entry^, edit)
    return UnplaceLayoutResponse(entry=Optional[ProtoEntry](numbered^))


def layout_put_device[B: Backend](
    c: Coordinator[B], caller: Caller, request: PutLayoutDeviceRequest
) raises LayoutRefused -> PutLayoutDeviceResponse:
    """`Layout.PutDevice`: adds a network device, or replaces every field of one. Refused: `unauthorized`, `forbidden`,
    `invalid_request`, `unknown_device`, `name_taken`, `capacity`, `store_failed`, `audit_unavailable`."""
    var by = _operator(caller)
    var about = String("device")
    if request.id.byte_length() > 0:
        about = request.id.copy()
    var entry = layout_entry(by, String(LAYOUT_DEVICE_PUT), about, request.reason)
    var role = Segment.DATA
    if request.role.value == NetworkRole.NETWORK_ROLE_BMC:
        role = Segment.BMC
    elif request.role.value != NetworkRole.NETWORK_ROLE_DATA:
        raise invalid_request()
    var device = Device(
        String(),
        request.name,
        role,
        request.console_host,
        request.console_device,
        request.management_mac,
        request.notes,
    )
    var edit = _PutDeviceEdit(request.id, device)
    var numbered = change_layout(c, entry^, edit)
    return PutLayoutDeviceResponse(device=edit.kept.copy(), entry=Optional[ProtoEntry](numbered^))


def layout_remove_device[B: Backend](
    c: Coordinator[B], caller: Caller, request: RemoveLayoutDeviceRequest
) raises LayoutRefused -> RemoveLayoutDeviceResponse:
    """`Layout.RemoveDevice`: removes a network device and its placement. Refused: `unauthorized`, `forbidden`,
    `invalid_request`, `unknown_device`, `store_failed`, `audit_unavailable`."""
    var by = _operator(caller)
    var entry = layout_entry(by, String(LAYOUT_DEVICE_REMOVE), request.id, request.reason)
    var edit = _RemoveDeviceEdit(request.id)
    var numbered = change_layout(c, entry^, edit)
    return RemoveLayoutDeviceResponse(entry=Optional[ProtoEntry](numbered^))


def layout_put_sled[B: Backend](
    c: Coordinator[B], caller: Caller, request: PutLayoutSledRequest
) raises LayoutRefused -> PutLayoutSledResponse:
    """`Layout.PutSled`: adds a sled to a rack, or moves or resizes one. Refused: `unauthorized`, `forbidden`,
    `invalid_request`, `unknown_sled`, `unknown_rack`, `out_of_rack`, `overlap`, `in_use`, `capacity`, `store_failed`,
    `audit_unavailable`."""
    var by = _operator(caller)
    var about = String("sled")
    if request.id.byte_length() > 0:
        about = request.id.copy()
    var entry = layout_entry(by, String(LAYOUT_SLED_PUT), about, request.reason)
    var edit = _PutSledEdit(request.id, request.rack, request.u, request.height_u, request.slots, request.label)
    var numbered = change_layout(c, entry^, edit)
    return PutLayoutSledResponse(sled=edit.sled.copy(), entry=Optional[ProtoEntry](numbered^))


def layout_remove_sled[B: Backend](
    c: Coordinator[B], caller: Caller, request: RemoveLayoutSledRequest
) raises LayoutRefused -> RemoveLayoutSledResponse:
    """`Layout.RemoveSled`: removes a sled that carries nothing. Refused: `unauthorized`, `forbidden`, `invalid_request`,
    `unknown_sled`, `in_use`, `store_failed`, `audit_unavailable`."""
    var by = _operator(caller)
    var entry = layout_entry(by, String(LAYOUT_SLED_REMOVE), request.id, request.reason)
    var edit = _RemoveSledEdit(request.id)
    var numbered = change_layout(c, entry^, edit)
    return RemoveLayoutSledResponse(entry=Optional[ProtoEntry](numbered^))
