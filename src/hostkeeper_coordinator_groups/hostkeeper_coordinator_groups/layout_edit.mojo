# =============================================================================
# layout_edit.mojo -- the changes of the lab's layout that touch its name, rows and racks.
# =============================================================================
#
# The port of the changes of crates/hostkeeper-coordinator/src/layout.rs (`with_name`, `with_next_row`, `without_row`,
# `with_rack`, `without_rack`) and of the accessors the changes of the devices and the sleds need. The layout, its limits and
# the rules `Layout.build(...)` judges the result by are the coordinator store's; each change here makes the parts it changes and
# has `build` judge the whole, as the Rust does, so a change that breaks a rule is that rule's `LayoutError`.
#
# Differences from the Rust:
# - the Rust's methods of `Layout` are free functions taking the layout, as `Layout` is the store's type and a package may
#   not add methods to another's;
# - a change that answers what it made as well as the layout (`(Self, Row)`) answers a `Made[T]`.
# =============================================================================

from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.layout_sled import Extras
from hostkeeper_coordinator_store.layout_types import Placement, Rack, Row, next_id
from hostkeeper_coordinator_store.ordered import OrderedMap


struct Made[T: Copyable & Deinitable](Copyable, Movable):
    """A layout a change made, and what the change kept of what it was asked for."""

    var layout: Layout
    var kept: Self.T

    def __init__(out self, var layout: Layout, var kept: Self.T):
        self.layout = layout^
        self.kept = kept^


def parse_u64(text: String) -> Optional[UInt64]:
    """Rust's `text.parse::<u64>()`: an optional `+`, then digits that fit in 64 bits."""
    var bytes = text.as_bytes()
    var i = 0
    if len(bytes) > 1 and bytes[0] == 43:
        i = 1
    if i >= len(bytes):
        return Optional[UInt64]()
    var value = UInt64(0)
    while i < len(bytes):
        if bytes[i] < 48 or bytes[i] > 57:
            return Optional[UInt64]()
        var digit = UInt64(bytes[i] - 48)
        if value > (UInt64(0xFFFFFFFFFFFFFFFF) - digit) // 10:
            return Optional[UInt64]()
        value = value * 10 + digit
        i += 1
    return Optional[UInt64](value)


def extras_of(layout: Layout) -> Extras:
    """The devices, sleds and subjects on sleds of `layout`, to carry through a change of another part."""
    return Extras(layout.devices.copy(), layout.sleds.copy(), layout.sled_items.copy())


def rebuilt(
    layout: Layout, var extras: Extras, var rows: OrderedMap[Row], var racks: OrderedMap[Rack]
) raises LayoutError -> Layout:
    """The layout of `layout`'s name, the `rows` and `racks` and `extras`, judged whole."""
    return Layout.build(extras^, layout.name.copy(), rows^, racks^, OrderedMap[Placement]())


def _next_number(highest: Optional[UInt32]) -> UInt32:
    """One more than `highest`, saturating; 0 for none."""
    if not highest:
        return 0
    if highest.value() == UInt32(0xFFFFFFFF):
        return highest.value()
    return highest.value() + 1


def with_name(layout: Layout, name: String) raises LayoutError -> Layout:
    """The layout named `name`. Raises `LayoutError.INVALID`: the name breaks its rule, or is empty."""
    if name.byte_length() == 0:
        raise LayoutError.invalid(String("the name is 1 or more characters"))
    return Layout.build(
        extras_of(layout), name.copy(), layout.rows.copy(), layout.racks.copy(), OrderedMap[Placement]()
    )


def with_next_row(layout: Layout) raises LayoutError -> Made[Row]:
    """The layout with the next row added, and the row: its number is one more than the highest, 0 for the first. Raises
    `LayoutError.CAPACITY`: the layout holds the most rows."""
    var rows = layout.rows.copy()
    var id = next_id(String("row"), rows.keys())
    var highest = Optional[UInt32]()
    for i in range(len(rows)):
        var number = rows.value_at(i).number
        if not highest or number > highest.value():
            highest = Optional[UInt32](number)
    var row = Row(id, _next_number(highest))
    _ = rows.insert(id, row.copy())
    var next = rebuilt(layout, extras_of(layout), rows^, layout.racks.copy())
    return Made[Row](next^, row^)


def without_row(layout: Layout, id: String) raises LayoutError -> Layout:
    """The layout without the row `id`. Raises `UNKNOWN_ROW`, or `IN_USE` when a rack stands in it."""
    if not layout.rows.contains(id):
        raise LayoutError.unknown_row(id)
    for i in range(len(layout.racks)):
        if layout.racks.value_at(i).row == id:
            raise LayoutError.in_use(id)
    var rows = layout.rows.copy()
    _ = rows.remove(id)
    return rebuilt(layout, extras_of(layout), rows^, layout.racks.copy())


def with_rack(layout: Layout, id: String, row: String, height_u: UInt32) raises LayoutError -> Made[Rack]:
    """The layout with a rack added to the row `row`, or the rack `id` resized and, when `row` names another row, moved
    there, and the rack. A new rack, or one moved, takes the next number of its row (0 for the first). Raises
    `UNKNOWN_RACK`: `id` names no rack; any other: the result breaks a rule (a row the layout lacks, a height, a sled left out
    of the rack)."""
    var racks = layout.racks.copy()
    var held = Optional[Rack]()
    if id.byte_length() > 0:
        held = racks.get(id)
        if not held:
            raise LayoutError.unknown_rack(id)
    var rack_id = id.copy()
    if not held:
        rack_id = next_id(String("rack"), racks.keys())
    var in_row = row.copy()
    if row.byte_length() == 0 and held:
        in_row = held.value().row.copy()
    var number = UInt32(0)
    if held and held.value().row == in_row:
        number = held.value().number
    else:
        var highest = Optional[UInt32]()
        for i in range(len(racks)):
            var other = racks.value_at(i)
            if other.row == in_row and other.id != rack_id:
                if not highest or other.number > highest.value():
                    highest = Optional[UInt32](other.number)
        number = _next_number(highest)
    var rack = Rack(rack_id, in_row, number, height_u)
    _ = racks.insert(rack_id, rack.copy())
    var next = rebuilt(layout, extras_of(layout), layout.rows.copy(), racks^)
    return Made[Rack](next^, rack^)


def without_rack(layout: Layout, id: String) raises LayoutError -> Layout:
    """The layout without the rack `id`. Raises `UNKNOWN_RACK`, or `IN_USE` when a sled stands in it."""
    if not layout.racks.contains(id):
        raise LayoutError.unknown_rack(id)
    for i in range(len(layout.sleds)):
        if layout.sleds.value_at(i).rack == id:
            raise LayoutError.in_use(id)
    var racks = layout.racks.copy()
    _ = racks.remove(id)
    return rebuilt(layout, extras_of(layout), layout.rows.copy(), racks^)
