# =============================================================================
# testing_layout.mojo -- the builders the tests of the layout's changes share.
# =============================================================================
#
# The helpers of crates/hostkeeper-coordinator/src/layout_tests.rs (`host`, `small`), layout/sled_tests.rs (`subject`, `racks`,
# `sledded`, `on`, `refused`) and layout/device_tests.rs (`device`, `with`, `rack_layout`, `invalid`). A change that is refused
# raises a `LayoutError`; the `refused_*` builders answer the error as a value, or none when the change was accepted. It is a
# public module, since a test file cannot import a sibling test file.
# =============================================================================

from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.layout_device import Device, Segment
from hostkeeper_coordinator_store.layout_types import Kind, Placement, Subject

from hostkeeper_coordinator_groups.device_edit import with_device
from hostkeeper_coordinator_groups.layout_edit import with_name, with_next_row, with_rack
from hostkeeper_coordinator_groups.operator_layout import placement_of
from hostkeeper_coordinator_groups.sled_edit import with_placement, with_sled, with_sled_placement


def host(id: String) -> Subject:
    """The host `id` as a subject."""
    return Subject(Kind.HOST, id)


def subject(id: String) -> Subject:
    """The inventory entry `id` as a subject."""
    return Subject(Kind.INVENTORY, id)


def small() raises -> Layout:
    """A layout of the row `row-1` with the rack `rack-1`, 10 U high."""
    var held = with_next_row(Layout()).layout.copy()
    return with_rack(held, String(), String("row-1"), 10).layout.copy()


def racks() raises -> Layout:
    """Two racks (24 U and 10 U) in one row: `rack-1` and `rack-2`."""
    var made = with_next_row(Layout())
    var row = made.kept.id.copy()
    var next = with_rack(made.layout, String(), row, 24).layout.copy()
    return with_rack(next, String(), row, 10).layout.copy()


def sledded() raises -> Layout:
    """`racks()` with a 3 U sled at U 5 to 7 of `rack-1` carrying 8 slots: `sled-1`."""
    return with_sled(racks(), String(), String("rack-1"), 5, 3, 8, String("Studios")).layout.copy()


def placed(held: Layout, who: Subject, rack: String, u: UInt32, height_u: UInt32) raises -> Layout:
    """`held` with `who` placed in `rack` at U `u`, `height_u` high (a one-slot sled of its own)."""
    return with_placement(held, placement_of(who, rack, u, height_u)).layout.copy()


def on(layout: Layout, id: String, sled: String, slot: UInt32) raises -> Layout:
    """`layout` with the inventory entry `id` on the slot `slot` of `sled`."""
    return with_sled_placement(layout, subject(id), sled, Optional[UInt32](slot)).layout.copy()


def plain_device(name: String) -> Device:
    """A data-network device named `name`, every optional field empty."""
    return Device(String(), name, Segment.DATA, String(), String(), String(), String())


def refused_name(held: Layout, name: String) -> Optional[LayoutError]:
    var out = Optional[LayoutError]()
    try:
        _ = with_name(held, name)
    except e:
        out = Optional[LayoutError](e^)
    return out^


def refused_rack(held: Layout, id: String, row: String, height_u: UInt32) -> Optional[LayoutError]:
    var out = Optional[LayoutError]()
    try:
        _ = with_rack(held, id, row, height_u)
    except e:
        out = Optional[LayoutError](e^)
    return out^


def refused_placement(held: Layout, placement: Placement) -> Optional[LayoutError]:
    var out = Optional[LayoutError]()
    try:
        _ = with_placement(held, placement)
    except e:
        out = Optional[LayoutError](e^)
    return out^


def refused_device(held: Layout, id: String, device: Device) -> Optional[LayoutError]:
    var out = Optional[LayoutError]()
    try:
        _ = with_device(held, id, device.copy())
    except e:
        out = Optional[LayoutError](e^)
    return out^


def refused_sled(
    held: Layout, id: String, rack: String, u: UInt32, height_u: UInt32, slots: UInt32, label: String
) -> Optional[LayoutError]:
    var out = Optional[LayoutError]()
    try:
        _ = with_sled(held, id, rack, u, height_u, slots, label)
    except e:
        out = Optional[LayoutError](e^)
    return out^


def refused_slot(held: Layout, who: Subject, sled: String, slot: Optional[UInt32]) -> Optional[LayoutError]:
    var out = Optional[LayoutError]()
    try:
        _ = with_sled_placement(held, who, sled, slot)
    except e:
        out = Optional[LayoutError](e^)
    return out^


def kind_of(why: Optional[LayoutError]) -> Int:
    """The kind of the refusal, or -1 when the change was accepted."""
    if not why:
        return -1
    return Int(why.value().kind)
