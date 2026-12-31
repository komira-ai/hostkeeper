# =============================================================================
# testing_calls.mojo -- the requests and the readings the tests of the `Layout` calls share.
# =============================================================================
#
# The helpers of crates/hostkeeper-coordinator/src/operator_layout_tests.rs (`host`, `place`, `get`, `rack_of`, `audit_actions`,
# `unplace`, `remove_row`, `remove_rack`, `switch`) and operator_layout_sled_tests.rs (`sled_at`, `on_sled`, `sled_world`), over
# the groups' rig. A request is a proto message whose fields are all given, as Mojo's generated messages have no defaults; the
# `*_refusal` helpers make one call and answer the number of the refusal it was refused with, or -1 when it was accepted. It is a
# public module, since a test file cannot import a sibling test file.
# =============================================================================

from hostkeeper_proto.layout import (
    AddLayoutRowRequest,
    GetLayoutRequest,
    GetLayoutResponse,
    LayoutSubject,
    LayoutSubjectKind,
    NetworkRole,
    PlaceLayoutRequest,
    PutLayoutDeviceRequest,
    PutLayoutNameRequest,
    PutLayoutRackRequest,
    PutLayoutSledRequest,
    RemoveLayoutDeviceRequest,
    RemoveLayoutRackRequest,
    RemoveLayoutRowRequest,
    RemoveLayoutSledRequest,
    UnplaceLayoutRequest,
)

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.layout_proto import LayoutRefused
from hostkeeper_coordinator_groups.operator_layout import (
    layout_add_row,
    layout_get,
    layout_place,
    layout_put_device,
    layout_put_name,
    layout_put_rack,
    layout_put_sled,
    layout_remove_device,
    layout_remove_rack,
    layout_remove_row,
    layout_remove_sled,
    layout_unplace,
)
from hostkeeper_coordinator_groups.testing import GroupsRig, caller


def host_subject(id: String) -> Optional[LayoutSubject]:
    """The host `id` as the request names a subject."""
    return Optional[LayoutSubject](
        LayoutSubject(kind=LayoutSubjectKind(LayoutSubjectKind.LAYOUT_SUBJECT_KIND_HOST), id=id.copy())
    )


def entry_subject(id: String) -> Optional[LayoutSubject]:
    """The inventory entry `id` as the request names a subject."""
    return Optional[LayoutSubject](
        LayoutSubject(kind=LayoutSubjectKind(LayoutSubjectKind.LAYOUT_SUBJECT_KIND_INVENTORY), id=id.copy())
    )


def place_at(subject: Optional[LayoutSubject], rack: String, u: UInt32, h: UInt32) -> PlaceLayoutRequest:
    """A placement of `subject` in `rack` at U `u`, `h` high."""
    return PlaceLayoutRequest(
        subject=subject.copy(),
        rack=rack.copy(),
        height_u=h,
        u=u,
        reason=String(),
        sled=String(),
        slot=Optional[UInt32](),
    )


def on_sled(subject: Optional[LayoutSubject], sled: String, slot: Optional[UInt32]) -> PlaceLayoutRequest:
    """A placement of `subject` on `sled`, on `slot` or on the lowest free one."""
    return PlaceLayoutRequest(
        subject=subject.copy(),
        rack=String(),
        height_u=0,
        u=0,
        reason=String(),
        sled=sled.copy(),
        slot=slot,
    )


def rack_of(row: String, height_u: UInt32) -> PutLayoutRackRequest:
    """A new rack in `row`, `height_u` high (0: the default)."""
    return PutLayoutRackRequest(id=String(), row=row.copy(), height_u=height_u, reason=String())


def unplace(id: String) -> UnplaceLayoutRequest:
    return UnplaceLayoutRequest(subject=host_subject(id), reason=String())


def remove_row(id: String) -> RemoveLayoutRowRequest:
    return RemoveLayoutRowRequest(id=id.copy(), reason=String())


def remove_rack(id: String) -> RemoveLayoutRackRequest:
    return RemoveLayoutRackRequest(id=id.copy(), reason=String())


def remove_sled(id: String) -> RemoveLayoutSledRequest:
    return RemoveLayoutSledRequest(id=id.copy(), reason=String())


def remove_device(id: String) -> RemoveLayoutDeviceRequest:
    return RemoveLayoutDeviceRequest(id=id.copy(), reason=String())


def add_row() -> AddLayoutRowRequest:
    return AddLayoutRowRequest(reason=String())


def name_of(name: String, reason: String) -> PutLayoutNameRequest:
    return PutLayoutNameRequest(name=name.copy(), reason=reason.copy())


def switch(name: String, role: Int) -> PutLayoutDeviceRequest:
    """A new device `name` of the network role number `role`."""
    return PutLayoutDeviceRequest(
        id=String(),
        name=name.copy(),
        role=NetworkRole(role),
        console_host=String(),
        console_device=String(),
        management_mac=String(),
        notes=String(),
        reason=String(),
    )


def sled_at(rack: String, u: UInt32, height_u: UInt32) -> PutLayoutSledRequest:
    """A new sled in `rack` from U `u`, `height_u` high, its slots and label left to the call."""
    return PutLayoutSledRequest(
        id=String(), rack=rack.copy(), u=u, height_u=height_u, label=String(), reason=String(), slots=0
    )


def get(rig: GroupsRig) raises -> GetLayoutResponse:
    """The layout as `Layout.Get` answers it to the operator."""
    return layout_get(rig.c, caller(), GetLayoutRequest())


def number_of(why: LayoutRefused) -> Int:
    return why.refusal.value


def place_refusal(rig: GroupsRig, request: PlaceLayoutRequest) -> Int:
    var number = -1
    try:
        _ = layout_place(rig.c, caller(), request)
    except why:
        number = number_of(why)
    return number


def rack_refusal(rig: GroupsRig, request: PutLayoutRackRequest) -> Int:
    var number = -1
    try:
        _ = layout_put_rack(rig.c, caller(), request)
    except why:
        number = number_of(why)
    return number


def name_refusal(rig: GroupsRig, request: PutLayoutNameRequest) -> Int:
    var number = -1
    try:
        _ = layout_put_name(rig.c, caller(), request)
    except why:
        number = number_of(why)
    return number


def add_row_refusal(rig: GroupsRig) -> Int:
    var number = -1
    try:
        _ = layout_add_row(rig.c, caller(), add_row())
    except why:
        number = number_of(why)
    return number


def unplace_refusal(rig: GroupsRig, request: UnplaceLayoutRequest) -> Int:
    var number = -1
    try:
        _ = layout_unplace(rig.c, caller(), request)
    except why:
        number = number_of(why)
    return number


def remove_row_refusal(rig: GroupsRig, request: RemoveLayoutRowRequest) -> Int:
    var number = -1
    try:
        _ = layout_remove_row(rig.c, caller(), request)
    except why:
        number = number_of(why)
    return number


def remove_rack_refusal(rig: GroupsRig, request: RemoveLayoutRackRequest) -> Int:
    var number = -1
    try:
        _ = layout_remove_rack(rig.c, caller(), request)
    except why:
        number = number_of(why)
    return number


def audit_actions(rig: GroupsRig) -> List[String]:
    """What the audit holds, each line as `<action> <subject>` (`audit_actions`)."""
    var out = List[String]()
    var lines = rig.fake.audit()
    for i in range(len(lines)):
        var subject = String()
        if lines[i].detail.subject:
            subject = lines[i].detail.subject.value().copy()
        out.append(lines[i].action + " " + subject)
    return out^
