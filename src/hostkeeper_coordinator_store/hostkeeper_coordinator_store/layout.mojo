# =============================================================================
# layout.mojo -- the lab's layout, judged whole, as the store reads it.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/layout.rs: `Layout` (the cluster's name, rows, racks, devices, sleds and
# the subjects on sleds), `Layout`'s `build` with every rule the layout is judged by (the name, the limits `MAX_ROWS`,
# `MAX_RACKS`, `MAX_PLACEMENTS`, `MAX_HEIGHT_U`, the numbers of rows and racks, the devices, the sleds and what stands
# on them, the U no two sleds share), `Layout`'s `new`, its serde form (`to_json`: the layout written whole, each empty
# part left out) and `of_records`, which reads the stored records of the tables `lab_cluster`, `lab_rows`, `lab_racks`,
# `lab_devices`, `lab_sleds` and `lab_sled_items` and judges them. The records and the rules of each part are in
# layout_types.mojo, layout_device.mojo and layout_sled.mojo.
#
# Not ported: the changes (`with_name`, `with_next_row`, `with_rack`, `with_device`, `with_sled`, `with_placement`,
# `without_*`, `with_place_moved`), the address of a place, the file (`layout_path`, `encode_file`, `parse_file`) and
# `LayoutStore`: the store does not call them (the files backend is not ported).
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import JsonError, ObjectWriter
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout_device import Device, judge_devices, read_device
from hostkeeper_coordinator_store.layout_sled import (
    Extras,
    Sled,
    SledItem,
    Span,
    convert,
    judge_items,
    judge_sleds,
    read_sled,
    read_sled_item,
    spans,
)
from hostkeeper_coordinator_store.layout_types import (
    MAX_HEIGHT_U,
    MAX_NAME_CHARS,
    MAX_PLACEMENTS,
    MAX_RACKS,
    MAX_ROWS,
    Placement,
    Rack,
    Row,
    is_id,
    is_name,
    order_of,
    pad10,
    read_placement,
    read_rack,
    read_row,
)
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet, key_less


struct Record(Copyable, Movable):
    """A stored record: its key and its JSON, as a table's row holds them."""

    var key: String
    var value: JsonValue

    def __init__(out self, key: String, value: JsonValue):
        self.key = key.copy()
        self.value = value.copy()


struct Records(Copyable, Movable):
    """The stored records of the parts a later change added, by key, as `of_records` reads them."""

    var devices: List[Record]
    """The network devices."""
    var sleds: List[Record]
    """The sleds."""
    var items: List[Record]
    """The subjects on sleds."""

    def __init__(out self):
        self.devices = List[Record]()
        self.sleds = List[Record]()
        self.items = List[Record]()

    def __init__(
        out self,
        var devices: List[Record],
        var sleds: List[Record],
        var items: List[Record],
    ):
        self.devices = devices^
        self.sleds = sleds^
        self.items = items^


struct Layout(Copyable, Equatable, Movable):
    """Everything the layout holds, by id (rows, racks, sleds, devices) and by subject key (what stands on the sleds).
    A layout is made only by `Layout`'s `build` (or `new`, `of_records`), which judge it whole; the fields are read, not
    changed."""

    var name: String
    """The cluster's name; empty until it is named."""
    var rows: OrderedMap[Row]
    var racks: OrderedMap[Rack]
    var devices: OrderedMap[Device]
    var sleds: OrderedMap[Sled]
    var sled_items: OrderedMap[SledItem]

    def __init__(out self):
        """The empty layout, which is the state a coordinator starts in."""
        self.name = String()
        self.rows = OrderedMap[Row]()
        self.racks = OrderedMap[Rack]()
        self.devices = OrderedMap[Device]()
        self.sleds = OrderedMap[Sled]()
        self.sled_items = OrderedMap[SledItem]()

    def __init__(
        out self,
        var name: String,
        var rows: OrderedMap[Row],
        var racks: OrderedMap[Rack],
        var devices: OrderedMap[Device],
        var sleds: OrderedMap[Sled],
        var sled_items: OrderedMap[SledItem],
    ):
        """For `build` alone: the parts, already judged."""
        self.name = name^
        self.rows = rows^
        self.racks = racks^
        self.devices = devices^
        self.sleds = sleds^
        self.sled_items = sled_items^

    @staticmethod
    def new(
        var name: String,
        var rows: OrderedMap[Row],
        var racks: OrderedMap[Rack],
        var placements: OrderedMap[Placement],
    ) raises LayoutError -> Layout:
        """The layout of `name`, `rows`, `racks` and `placements`, each by its key and judged whole: every rule of
        `build`."""
        return Layout.build(Extras(), name^, rows^, racks^, placements^)

    @staticmethod
    def build(
        var extras: Extras,
        var name: String,
        var rows: OrderedMap[Row],
        var racks: OrderedMap[Rack],
        var placements: OrderedMap[Placement],
    ) raises LayoutError -> Layout:
        """The layout of `extras` (devices, sleds, subjects on sleds) and the parts `new` takes, judged whole: the
        first rule broken is the error. Each record is given its id (a subject on a sled its subject), and a placement
        of a layout from before sleds becomes an implicit sled."""
        var devices = judge_devices(extras.devices.copy())
        var sleds = extras.sleds.copy()
        var items = extras.items.copy()
        if name.byte_length() > 0 and not is_name(name):
            raise LayoutError.invalid(
                String("the name: 1 to ") + String(MAX_NAME_CHARS) + " of letters, digits, space, . _ -"
            )
        if len(rows) > MAX_ROWS:
            raise LayoutError.capacity(String(MAX_ROWS) + " rows")
        if len(racks) > MAX_RACKS:
            raise LayoutError.capacity(String(MAX_RACKS) + " racks")
        if len(placements) + len(items) > MAX_PLACEMENTS:
            raise LayoutError.capacity(String(MAX_PLACEMENTS) + " placements")
        var seen_rows = OrderedSet()
        for i in range(len(rows)):
            var id = rows.key_at(i)
            var row = rows.value_at(i)
            if not is_id(id, "row"):
                raise LayoutError.invalid(String("the row ") + id + ": an id is row-<n>")
            if not seen_rows.insert(pad10(UInt64(row.number))):
                raise LayoutError.name_taken(String("row ") + String(row.number))
            row.id = id.copy()
            rows.set_value_at(i, row^)
        var seen_racks = OrderedSet()
        for i in range(len(racks)):
            var id = racks.key_at(i)
            var rack = racks.value_at(i)
            if not is_id(id, "rack"):
                raise LayoutError.invalid(String("the rack ") + id + ": an id is rack-<n>")
            if rack.height_u < 1 or rack.height_u > MAX_HEIGHT_U:
                raise LayoutError.invalid(
                    String("the rack ") + id + ": a height is 1 to " + String(MAX_HEIGHT_U) + " U"
                )
            if not rows.contains(rack.row):
                raise LayoutError.unknown_row(rack.row)
            if not seen_racks.insert(rack.row + "\0" + pad10(UInt64(rack.number))):
                raise LayoutError.name_taken(String("rack ") + String(rack.number))
            rack.id = id.copy()
            racks.set_value_at(i, rack^)
        convert(sleds, items, placements)
        judge_sleds(sleds, racks)
        _check_overlaps(sleds)
        judge_items(items, sleds)
        return Layout(name^, rows^, racks^, devices^, sleds^, items^)

    @staticmethod
    def of_records(
        place: String,
        var name: String,
        rows: List[Record],
        racks: List[Record],
        placements: List[Record],
        extras: Records,
    ) raises LayoutError -> Layout:
        """The layout the stored records hold, each by its key, as the file's reader reads them: `place` names the
        table in a refusal. The devices, sleds and subjects on sleds are read first, then the rows, racks and
        placements; a later record of one key replaces an earlier one.

        Raises `LayoutError.STORED` naming `place`: a record does not read (``the record <key>: <serde's words>``), or
        the layout breaks a rule of `build` (its words)."""
        var devices = OrderedMap[Device]()
        for i in range(len(extras.devices)):
            try:
                _ = devices.insert(extras.devices[i].key, read_device(extras.devices[i].value))
            except e:
                raise _unread(place, extras.devices[i].key, e)
        var sleds = OrderedMap[Sled]()
        for i in range(len(extras.sleds)):
            try:
                _ = sleds.insert(extras.sleds[i].key, read_sled(extras.sleds[i].value))
            except e:
                raise _unread(place, extras.sleds[i].key, e)
        var items = OrderedMap[SledItem]()
        for i in range(len(extras.items)):
            try:
                _ = items.insert(extras.items[i].key, read_sled_item(extras.items[i].value))
            except e:
                raise _unread(place, extras.items[i].key, e)
        var read_rows = OrderedMap[Row]()
        for i in range(len(rows)):
            try:
                _ = read_rows.insert(rows[i].key, read_row(rows[i].value))
            except e:
                raise _unread(place, rows[i].key, e)
        var read_racks = OrderedMap[Rack]()
        for i in range(len(racks)):
            try:
                _ = read_racks.insert(racks[i].key, read_rack(racks[i].value))
            except e:
                raise _unread(place, racks[i].key, e)
        var read_placements = OrderedMap[Placement]()
        for i in range(len(placements)):
            try:
                _ = read_placements.insert(placements[i].key, read_placement(placements[i].value))
            except e:
                raise _unread(place, placements[i].key, e)
        try:
            return Layout.build(
                Extras(devices^, sleds^, items^), name^, read_rows^, read_racks^, read_placements^
            )
        except e:
            raise LayoutError.stored(place, String(e))

    def is_empty(self) -> Bool:
        """Whether the layout holds nothing."""
        return self == Layout()

    def row_list(self) -> List[Row]:
        """Every row, by number (then id)."""
        var keys = List[String]()
        for i in range(len(self.rows)):
            var row = self.rows.value_at(i)
            keys.append(pad10(UInt64(row.number)) + row.id)
        var out = List[Row]()
        for at in order_of(keys):
            out.append(self.rows.value_at(at))
        return out^

    def rack_list(self) -> List[Rack]:
        """Every rack, by row number, then rack number, then id."""
        var keys = List[String]()
        for i in range(len(self.racks)):
            var rack = self.racks.value_at(i)
            var row_number = UInt64(0)
            var row = self.rows.get(rack.row)
            if row:
                row_number = UInt64(row.value().number)
            keys.append(pad10(row_number) + pad10(UInt64(rack.number)) + rack.id)
        var out = List[Rack]()
        for at in order_of(keys):
            out.append(self.racks.value_at(at))
        return out^

    def device_list(self) -> List[Device]:
        """Every device, by name, then id."""
        var keys = List[String]()
        for i in range(len(self.devices)):
            var device = self.devices.value_at(i)
            keys.append(device.name + "\0" + device.id)
        var out = List[Device]()
        for at in order_of(keys):
            out.append(self.devices.value_at(at))
        return out^

    def sled_list(self) -> List[Sled]:
        """Every sled, by rack id, then lowest U, then id."""
        var keys = List[String]()
        for i in range(len(self.sleds)):
            var sled = self.sleds.value_at(i)
            keys.append(sled.rack + "\0" + pad10(UInt64(sled.u)) + "\0" + sled.id)
        var out = List[Sled]()
        for at in order_of(keys):
            out.append(self.sleds.value_at(at))
        return out^

    def sled_item_list(self) -> List[SledItem]:
        """Every subject on a sled, by sled id, then slot."""
        var keys = List[String]()
        for i in range(len(self.sled_items)):
            var item = self.sled_items.value_at(i)
            keys.append(item.sled + "\0" + pad10(UInt64(item.slot)))
        var out = List[SledItem]()
        for at in order_of(keys):
            out.append(self.sled_items.value_at(at))
        return out^

    def to_json(self) -> JsonValue:
        """The layout written whole, as serde writes it: `name`, `rows`, `racks`, `devices`, `sleds` and `sled_items`,
        each left out when empty, each record in its field order, each map in key order."""
        var w = ObjectWriter(False)
        if self.name.byte_length() > 0:
            w.put_string("name", self.name)
        w.put_unless_empty("rows", _rows_json(self.rows))
        w.put_unless_empty("racks", _racks_json(self.racks))
        w.put_unless_empty("devices", _devices_json(self.devices))
        w.put_unless_empty("sleds", _sleds_json(self.sleds))
        w.put_unless_empty("sled_items", _items_json(self.sled_items))
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.rows == other.rows
            and self.racks == other.racks
            and self.devices == other.devices
            and self.sleds == other.sleds
            and self.sled_items == other.sled_items
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _unread(place: String, key: String, e: JsonError) -> LayoutError:
    """The refusal of a record that does not read: `<place>: the record <key>: <why>; ...`."""
    return LayoutError.stored(place, String("the record ") + key + ": " + e.text)


def _span_before(a: Span, b: Span) -> Bool:
    """Whether the span `a` sorts before `b`: by lowest U, highest U, then id."""
    if a.low != b.low:
        return a.low < b.low
    if a.high != b.high:
        return a.high < b.high
    return key_less(a.id, b.id)


def _check_overlaps(sleds: OrderedMap[Sled]) raises LayoutError:
    """Refuses two sleds of a rack that share a U: `Overlap` naming the rack and the two sleds that sort first."""
    var all = spans(sleds)
    var racks = OrderedSet()
    for i in range(len(all)):
        _ = racks.insert(all[i].rack)
    for r in range(len(racks)):
        var rack = racks.key_at(r)
        var held = List[Span]()
        for i in range(len(all)):
            if all[i].rack == rack:
                var at = len(held)
                while at > 0 and _span_before(all[i], held[at - 1]):
                    at -= 1
                held.insert(at, all[i].copy())
        for k in range(1, len(held)):
            if held[k].low <= held[k - 1].high:
                raise LayoutError.overlap(rack, held[k - 1].id, held[k].id)


def _rows_json(rows: OrderedMap[Row]) -> JsonValue:
    var w = ObjectWriter(True)
    for i in range(len(rows)):
        w.put(rows.key_at(i), rows.value_at(i).to_json(False))
    return w^.build()


def _racks_json(racks: OrderedMap[Rack]) -> JsonValue:
    var w = ObjectWriter(True)
    for i in range(len(racks)):
        w.put(racks.key_at(i), racks.value_at(i).to_json(False))
    return w^.build()


def _devices_json(devices: OrderedMap[Device]) -> JsonValue:
    var w = ObjectWriter(True)
    for i in range(len(devices)):
        w.put(devices.key_at(i), devices.value_at(i).to_json(False))
    return w^.build()


def _sleds_json(sleds: OrderedMap[Sled]) -> JsonValue:
    var w = ObjectWriter(True)
    for i in range(len(sleds)):
        w.put(sleds.key_at(i), sleds.value_at(i).to_json(False))
    return w^.build()


def _items_json(items: OrderedMap[SledItem]) -> JsonValue:
    var w = ObjectWriter(True)
    for i in range(len(items)):
        w.put(items.key_at(i), items.value_at(i).to_json(False))
    return w^.build()
