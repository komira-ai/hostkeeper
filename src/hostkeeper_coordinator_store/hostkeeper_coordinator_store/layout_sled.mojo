# =============================================================================
# layout_sled.mojo -- the lab's sleds and what stands on them.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/layout/sled.rs: `Sled` and `SledItem` with their serde forms, `Extras`
# (the devices, sleds and subjects on sleds that travel together), and the judgement `Layout::build` runs on them:
# `convert` (the placements of a layout from before sleds become implicit one-slot sleds), `judge_sleds`,
# `judge_items` and `spans`. The accessors and changes of a layout (`with_sled`, `with_placement`, `address`, ...) are
# not ported.
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    bool_or,
    req_string,
    req_u32,
    string_or,
    struct_object,
    u32_or,
)
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout_device import Device
from hostkeeper_coordinator_store.layout_types import (
    MAX_HEIGHT_U,
    MAX_NAME_CHARS,
    MAX_PLACEMENTS,
    Kind,
    Placement,
    Rack,
    Subject,
    checked_subject,
    is_id,
    is_name,
    next_id,
)
from hostkeeper_coordinator_store.ordered import OrderedMap, key_less

comptime MAX_SLEDS: Int = MAX_PLACEMENTS
"""The most sleds the layout holds."""
comptime MAX_SLED_HEIGHT_U: UInt32 = MAX_HEIGHT_U
"""The most U a sled is high: a rack's."""
comptime MAX_SLOTS: UInt32 = 8
"""The most subjects a sled carries: slots 0 to this minus 1."""
comptime _U32_MAX: UInt64 = 4294967295


struct Sled(Copyable, Equatable, Movable):
    """A sled, as the layout keeps it. `id` (`sled-<n>`) is the key of the record and is not in its JSON."""

    var id: String
    var rack: String
    """The id of the rack it stands in."""
    var u: UInt32
    """The lowest U it occupies (U 1 is the bottom)."""
    var height_u: UInt32
    """How many U it occupies, 1 to `MAX_SLED_HEIGHT_U`."""
    var label: String
    """0 to `MAX_NAME_CHARS` characters of the cluster name's set; empty for none."""
    var slots: UInt32
    """How many slots it carries side by side, 1 to `MAX_SLOTS`; 1 when the record has none."""
    var implicit: Bool
    """Made by a placement by rack and U, and gone when its subject leaves; a sled put by hand is not."""

    def __init__(
        out self,
        id: String,
        rack: String,
        u: UInt32,
        height_u: UInt32,
        label: String,
        slots: UInt32,
        implicit: Bool,
    ):
        self.id = id.copy()
        self.rack = rack.copy()
        self.u = u
        self.height_u = height_u
        self.label = label.copy()
        self.slots = slots
        self.implicit = implicit

    def top(self) -> UInt32:
        """The highest U it occupies (`u + height_u - 1`, saturating)."""
        var sum = UInt64(self.u) + UInt64(self.height_u)
        if sum > _U32_MAX:
            sum = _U32_MAX
        if sum == 0:
            return 0
        return UInt32(sum - 1)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.rack == other.rack
            and self.u == other.u
            and self.height_u == other.height_u
            and self.label == other.label
            and self.slots == other.slots
            and self.implicit == other.implicit
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_json(self, by_key: Bool) -> JsonValue:
        """The record as JSON: `rack`, `u`, `height_u`, and `label` when not empty, `slots` when not 1 and `implicit`
        when true (`by_key`: members in key order, as `serde_json::to_value`; else in field order)."""
        var w = ObjectWriter(by_key)
        w.put_string("rack", self.rack)
        w.put_u32("u", self.u)
        w.put_u32("height_u", self.height_u)
        if self.label.byte_length() > 0:
            w.put_string("label", self.label)
        if self.slots != 1:
            w.put_u32("slots", self.slots)
        if self.implicit:
            w.put_bool("implicit", True)
        return w^.build()


struct SledItem(Copyable, Equatable, Movable):
    """A subject on a sled. `subject` is the key of the record and is not in its JSON."""

    var subject: Subject
    var sled: String
    """The id of the sled."""
    var slot: UInt32
    """Its slot, 0 to `MAX_SLOTS` minus 1, counted from the left as one faces the rack."""

    def __init__(out self, subject: Subject, sled: String, slot: UInt32):
        self.subject = subject.copy()
        self.sled = sled.copy()
        self.slot = slot

    def __eq__(self, other: Self) -> Bool:
        return self.subject == other.subject and self.sled == other.sled and self.slot == other.slot

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_json(self, by_key: Bool) -> JsonValue:
        """The record as JSON: `sled` and `slot` (see `Sled.to_json` for `by_key`)."""
        var w = ObjectWriter(by_key)
        w.put_string("sled", self.sled)
        w.put_u32("slot", self.slot)
        return w^.build()


def read_sled(value: JsonValue) raises JsonError -> Sled:
    """A sled read from a `serde_json::Value` (a member it does not know is skipped; `slots` defaults to 1)."""
    var obj = struct_object(value, "struct Sled", "rack u height_u label? slots? implicit?", False)
    var rack = req_string(obj, "rack", False)
    var u = req_u32(obj, "u", False)
    var height_u = req_u32(obj, "height_u", False)
    var label = string_or(obj, "label", String(), False)
    var slots = u32_or(obj, "slots", 1, False)
    var implicit = bool_or(obj, "implicit", False, False)
    return Sled(String(), rack, u, height_u, label, slots, implicit)


def read_sled_item(value: JsonValue) raises JsonError -> SledItem:
    """A subject on a sled read from a `serde_json::Value`, its subject not yet set (`Subject.unplaced()`)."""
    var obj = struct_object(value, "struct SledItem", "sled slot", False)
    var sled = req_string(obj, "sled", False)
    var slot = req_u32(obj, "slot", False)
    return SledItem(Subject.unplaced(), sled, slot)


struct Extras(Copyable, Movable):
    """The parts of the layout besides the rows, racks and name: the devices, the sleds and what stands on them."""

    var devices: OrderedMap[Device]
    """The network devices, by id."""
    var sleds: OrderedMap[Sled]
    """The sleds, by id."""
    var items: OrderedMap[SledItem]
    """The subjects on sleds, by subject key."""

    def __init__(out self):
        self.devices = OrderedMap[Device]()
        self.sleds = OrderedMap[Sled]()
        self.items = OrderedMap[SledItem]()

    def __init__(
        out self,
        var devices: OrderedMap[Device],
        var sleds: OrderedMap[Sled],
        var items: OrderedMap[SledItem],
    ):
        self.devices = devices^
        self.sleds = sleds^
        self.items = items^


def _invalid(id: String, why: String) -> LayoutError:
    return LayoutError.invalid(String("the sled ") + id + ": " + why)


def judge_sleds(mut sleds: OrderedMap[Sled], racks: OrderedMap[Rack]) raises LayoutError:
    """Checks the sleds against the racks and puts each one's id in it."""
    if len(sleds) > MAX_SLEDS:
        raise LayoutError.capacity(String(MAX_SLEDS) + " sleds")
    for i in range(len(sleds)):
        var id = sleds.key_at(i)
        var sled = sleds.value_at(i)
        if not is_id(id, "sled"):
            raise _invalid(id, "an id is sled-<n>")
        if sled.height_u < 1 or sled.height_u > MAX_SLED_HEIGHT_U or sled.u == 0:
            raise _invalid(
                id,
                String("a U is 1 or more, a height is 1 to ") + String(MAX_SLED_HEIGHT_U) + " U",
            )
        if sled.slots < 1 or sled.slots > MAX_SLOTS:
            raise _invalid(id, String("slots are 1 to ") + String(MAX_SLOTS))
        if sled.label.byte_length() > 0 and not is_name(sled.label):
            raise _invalid(
                id,
                String("the label is 1 to ")
                + String(MAX_NAME_CHARS)
                + " of letters, digits, space, . _ -",
            )
        var rack = racks.get(sled.rack)
        if not rack:
            raise LayoutError.unknown_rack(sled.rack)
        var height = rack.value().height_u
        if sled.top() > height:
            raise LayoutError.out_of_rack(sled.rack, id, height)
        sled.id = id.copy()
        sleds.set_value_at(i, sled^)


def _placed_before(
    a_rack: String, a_u: UInt32, a_key: String, b_rack: String, b_u: UInt32, b_key: String
) -> Bool:
    """Whether (rack, U, key) of `a` sorts before that of `b`."""
    if a_rack != b_rack:
        return key_less(a_rack, b_rack)
    if a_u != b_u:
        return a_u < b_u
    return key_less(a_key, b_key)


def convert(
    mut sleds: OrderedMap[Sled], mut items: OrderedMap[SledItem], placements: OrderedMap[Placement]
) raises LayoutError:
    """Turns the placements (rack, lowest U, height) of a layout from before sleds into implicit sleds with the subject
    on slot 0, in the order of rack, U and key: the same sled ids on every start."""
    var order = List[Int]()
    for i in range(len(placements)):
        var at = len(order)
        var mine = placements.value_at(i)
        while at > 0:
            var other = placements.value_at(order[at - 1])
            if not _placed_before(
                mine.rack, mine.u, placements.key_at(i), other.rack, other.u, placements.key_at(order[at - 1])
            ):
                break
            at -= 1
        order.insert(at, i)
    for n in range(len(order)):
        var key = placements.key_at(order[n])
        var placement = placements.value_at(order[n])
        var subject = checked_subject(key)
        if placement.u == 0 or placement.height_u == 0:
            raise LayoutError.invalid(String("the placement ") + key + ": a U and a height are 1 or more")
        if items.contains(key):
            raise LayoutError.invalid(String("the placement ") + key + ": in a rack and on a sled")
        var id = next_id("sled", sleds.keys())
        _ = sleds.insert(
            id,
            Sled(id, placement.rack, placement.u, placement.height_u, String(), 1, True),
        )
        _ = items.insert(key, SledItem(subject, id, 0))


def judge_items(mut items: OrderedMap[SledItem], sleds: OrderedMap[Sled]) raises LayoutError:
    """Checks what stands on the sleds against the sleds, and puts each subject in its record."""
    var taken = OrderedMap[String]()
    for i in range(len(items)):
        var key = items.key_at(i)
        var item = items.value_at(i)
        var subject = checked_subject(key)
        var held = sleds.get(item.sled)
        if not held:
            raise LayoutError.unknown_sled(item.sled)
        var slots = held.value().slots
        if item.slot >= slots:
            raise LayoutError.invalid(
                String("the placement ")
                + key
                + ": a slot of "
                + item.sled
                + " is 0 to "
                + String(slots - 1)
            )
        var place = item.sled + "\0" + String(item.slot)
        var first = taken.insert(place, key)
        if first:
            raise LayoutError.slot_taken(item.sled, item.slot, first.value(), key)
        item.subject = subject^
        items.set_value_at(i, item^)


struct Span(Copyable, Movable):
    """The U range a sled holds, as the overlap check takes it."""

    var rack: String
    var low: UInt32
    var high: UInt32
    var id: String

    def __init__(out self, rack: String, low: UInt32, high: UInt32, id: String):
        self.rack = rack.copy()
        self.low = low
        self.high = high
        self.id = id.copy()


def spans(sleds: OrderedMap[Sled]) -> List[Span]:
    """The U ranges the sleds hold, in the order of their ids: (rack, lowest, highest, id)."""
    var out = List[Span]()
    for i in range(len(sleds)):
        var sled = sleds.value_at(i)
        out.append(Span(sled.rack, sled.u, sled.top(), sleds.key_at(i)))
    return out^
