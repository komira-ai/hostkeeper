# =============================================================================
# sled_edit.mojo -- the lab's sleds and what stands on them: their changes and their addresses.
# =============================================================================
#
# The port of the `impl Layout` and `release` of crates/hostkeeper-coordinator/src/layout/sled.rs: the lists and lookups
# (`placements`, `placement`, `sled_item`, `occupants`), the numbers and addresses (`sled_number`, `sled_address`, `address`,
# `free_slot`), and the changes (`with_sled`, `without_sled`, `with_sled_placement`, `with_placement`, `with_place_moved`,
# `without_placement`, `release`). The sled, the subject on it and the rules `Layout.build(...)` judges them by are the coordinator
# store's (layout_sled.mojo). See layout_edit.mojo for how the Rust's methods of `Layout` are written here.
# =============================================================================

from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.layout_sled import Extras, Sled, SledItem
from hostkeeper_coordinator_store.layout_types import Placement, Subject, next_id, order_of, pad10

from hostkeeper_coordinator_groups.layout_edit import Made, extras_of, rebuilt


@fieldwise_init
struct Place(Copyable, Movable):
    """Where a subject stands: its place on a sled, and the sled."""

    var item: SledItem
    var sled: Sled


def sled_item(layout: Layout, subject: Subject) -> Optional[SledItem]:
    """The place of `subject` on a sled."""
    return layout.sled_items.get(subject.key())


def placements(layout: Layout) -> List[Place]:
    """Every placed subject with its sled, by rack id, lowest U of the sled, then slot."""
    var found = List[Place]()
    var keys = List[String]()
    for i in range(len(layout.sled_items)):
        var item = layout.sled_items.value_at(i)
        var sled = layout.sleds.get(item.sled)
        if sled:
            var held = sled.value().copy()
            keys.append(
                held.rack + "\0" + pad10(UInt64(held.u)) + "\0" + held.id + "\0" + pad10(UInt64(item.slot))
            )
            found.append(Place(item^, held^))
    var out = List[Place]()
    for at in order_of(keys):
        out.append(found[at].copy())
    return out^


def placement(layout: Layout, subject: Subject) -> Optional[Place]:
    """Where `subject` stands: its slot and the sled."""
    var item = layout.sled_items.get(subject.key())
    if not item:
        return Optional[Place]()
    var sled = layout.sleds.get(item.value().sled)
    if not sled:
        return Optional[Place]()
    return Optional[Place](Place(item.take(), sled.take()))


def occupants(layout: Layout, id: String) -> List[String]:
    """The keys of the subjects on the sled `id`, by slot."""
    var held = List[SledItem]()
    var keys = List[String]()
    for i in range(len(layout.sled_items)):
        var item = layout.sled_items.value_at(i)
        if item.sled == id:
            keys.append(pad10(UInt64(item.slot)))
            held.append(item^)
    var out = List[String]()
    for at in order_of(keys):
        out.append(held[at].subject.key())
    return out^


def sled_number(layout: Layout, id: String) -> Optional[UInt32]:
    """The number of the sled `id`: its place among the sleds of its rack counting from the bottom, 0 for the lowest."""
    var sled = layout.sleds.get(id)
    if not sled:
        return Optional[UInt32]()
    var below = 0
    for i in range(len(layout.sleds)):
        var other = layout.sleds.value_at(i)
        if other.rack == sled.value().rack and other.u < sled.value().u:
            below += 1
    return Optional[UInt32](UInt32(below))


def sled_address(layout: Layout, sled: String) -> Optional[String]:
    """The address of the sled `sled`: `C0-R<row>-R<rack>-S<sled>`, every number counted from 0 (the cluster is always 0: a
    hostkeeper runs one lab), the row and the rack as numbered by the layout, the sled from the bottom of its rack. Computed,
    never stored."""
    var held = layout.sleds.get(sled)
    if not held:
        return Optional[String]()
    var rack = layout.racks.get(held.value().rack)
    if not rack:
        return Optional[String]()
    var row = layout.rows.get(rack.value().row)
    if not row:
        return Optional[String]()
    var number = sled_number(layout, sled)
    if not number:
        return Optional[String]()
    return Optional[String](
        String("C0-R") + String(row.value().number) + "-R" + String(rack.value().number) + "-S" + String(number.value())
    )


def address(layout: Layout, sled: String, slot: UInt32) -> Optional[String]:
    """The address of slot `slot` of the sled `sled`: the sled's with `-S<slot>`."""
    var base = sled_address(layout, sled)
    if not base:
        return Optional[String]()
    return Optional[String](base.value() + "-S" + String(slot))


def free_slot(layout: Layout, id: String) raises LayoutError -> UInt32:
    """The lowest slot of the sled `id` that no subject holds. Raises `CAPACITY` when every slot is held."""
    var slots = UInt32(0)
    var held = layout.sleds.get(id)
    if held:
        slots = held.value().slots
    for slot in range(Int(slots)):
        var taken = False
        for i in range(len(layout.sled_items)):
            var item = layout.sled_items.value_at(i)
            if item.sled == id and Int(item.slot) == slot:
                taken = True
                break
        if not taken:
            return UInt32(slot)
    raise LayoutError.capacity(String(slots) + " slots on " + id)


def release(mut extras: Extras, key: String, keep: String):
    """Takes the subject `key` off its sled, if it stands on one; an implicit sled that is then empty goes, unless it is
    `keep`."""
    var item = extras.items.remove(key)
    if not item:
        return
    var sled_id = item.value().sled.copy()
    if sled_id == keep:
        return
    var sled = extras.sleds.get(sled_id)
    if not sled or not sled.value().implicit:
        return
    for i in range(len(extras.items)):
        if extras.items.value_at(i).sled == sled_id:
            return
    _ = extras.sleds.remove(sled_id)


def with_sled(
    layout: Layout, id: String, rack: String, u: UInt32, height_u: UInt32, slots: UInt32, label: String
) raises LayoutError -> Made[Sled]:
    """The layout with a sled added to the rack `rack` (`id` empty: the next id, one more than the highest), or the sled `id`
    replaced: its rack, lowest U, height and label. What stands on it stays on it, so a sled that moves takes its subjects
    along. Also the sled as kept. Raises `UNKNOWN_SLED`: `id` names none; `SLED_IN_USE`: subjects stand on slots it would no
    longer have; any other: the result breaks a rule."""
    var extras = extras_of(layout)
    var key = id.copy()
    if id.byte_length() == 0:
        key = next_id(String("sled"), extras.sleds.keys())
    elif not extras.sleds.contains(id):
        raise LayoutError.unknown_sled(id)
    # A sled added by hand is not implicit; one replaced keeps what it was.
    var implicit = False
    var held = extras.sleds.get(key)
    if held:
        implicit = held.value().implicit
    _ = extras.sleds.insert(key, Sled(key, rack, u, height_u, label, slots, implicit))
    var crowded = List[String]()
    for i in range(len(layout.sled_items)):
        var item = layout.sled_items.value_at(i)
        if item.sled == key and item.slot >= slots:
            crowded.append(item.subject.key())
    if len(crowded) > 0:
        raise LayoutError.sled_in_use(key, crowded)
    var next = rebuilt(layout, extras^, layout.rows.copy(), layout.racks.copy())
    var kept = next.sleds.get(key).value().copy()
    return Made[Sled](next^, kept^)


def without_sled(layout: Layout, id: String) raises LayoutError -> Layout:
    """The layout without the sled `id`. Raises `UNKNOWN_SLED`, or `SLED_IN_USE` when subjects stand on it."""
    var extras = extras_of(layout)
    if not extras.sleds.remove(id):
        raise LayoutError.unknown_sled(id)
    var held = occupants(layout, id)
    if len(held) > 0:
        raise LayoutError.sled_in_use(id, held)
    return rebuilt(layout, extras^, layout.rows.copy(), layout.racks.copy())


def _finish_placement(layout: Layout, var extras: Extras, key: String) raises LayoutError -> Made[Place]:
    """The layout `extras` make and the place of the subject `key` in it."""
    var next = rebuilt(layout, extras^, layout.rows.copy(), layout.racks.copy())
    var item = next.sled_items.get(key).value().copy()
    var sled = next.sleds.get(item.sled).value().copy()
    return Made[Place](next^, Place(item^, sled^))


def with_sled_placement(
    layout: Layout, subject: Subject, sled: String, slot: Optional[UInt32]
) raises LayoutError -> Made[Place]:
    """The layout with `subject` put on the slot `slot` of the sled `sled` (none: the lowest free slot), moved there from
    where it was (another slot, another sled: an implicit sled it leaves empty goes), and the place as kept, with its sled.
    Raises `LayoutError`: the result breaks a rule (a sled the layout lacks, a slot past the last or taken, no free slot, a
    subject's id)."""
    var key = subject.key()
    var extras = extras_of(layout)
    release(extras, key, sled)
    var moved = rebuilt(layout, extras.copy(), layout.rows.copy(), layout.racks.copy())
    if not moved.sleds.contains(sled):
        raise LayoutError.unknown_sled(sled)
    var at = UInt32(0)
    if slot:
        at = slot.value()
    else:
        at = free_slot(moved, sled)
    _ = extras.items.insert(key, SledItem(subject.copy(), sled, at))
    return _finish_placement(layout, extras^, key)


def with_placement(layout: Layout, placement: Placement) raises LayoutError -> Made[Place]:
    """The layout with `placement` made: a new implicit sled in the rack at its U and height, with the subject on slot 0 of
    it, moved there from where it was. Also the place as kept, with its sled. Raises `LayoutError`: the result breaks a rule
    (a rack the layout lacks, a subject's id, a U outside the rack, a U another sled holds)."""
    var key = placement.subject.key()
    var extras = extras_of(layout)
    release(extras, key, String())
    var id = next_id(String("sled"), extras.sleds.keys())
    _ = extras.sleds.insert(id, Sled(id, placement.rack, placement.u, placement.height_u, String(), 1, True))
    _ = extras.items.insert(key, SledItem(placement.subject.copy(), id, 0))
    return _finish_placement(layout, extras^, key)


def with_place_moved(layout: Layout, source: Subject, to: Subject) raises LayoutError -> Optional[Layout]:
    """The layout with the place of `source` (its sled and slot) given to `to`, when `source` stands on a sled and `to` on
    none; none when either is not so, and nothing moves. A host's place goes to the inventory record the coordinator writes
    for it this way. Raises `LayoutError`: the result breaks a rule (`to`'s id)."""
    var extras = extras_of(layout)
    if extras.items.contains(to.key()):
        return Optional[Layout]()
    var item = extras.items.remove(source.key())
    if not item:
        return Optional[Layout]()
    _ = extras.items.insert(to.key(), SledItem(to.copy(), item.value().sled, item.value().slot))
    return Optional[Layout](rebuilt(layout, extras^, layout.rows.copy(), layout.racks.copy()))


def without_placement(layout: Layout, subject: Subject) raises LayoutError -> Layout:
    """The layout without the placement of `subject`; an implicit sled it leaves empty goes too. Raises `UNKNOWN_PLACEMENT`:
    it is not placed."""
    var key = subject.key()
    if not layout.sled_items.contains(key):
        raise LayoutError.unknown_placement(key)
    var extras = extras_of(layout)
    release(extras, key, String())
    return rebuilt(layout, extras^, layout.rows.copy(), layout.racks.copy())
