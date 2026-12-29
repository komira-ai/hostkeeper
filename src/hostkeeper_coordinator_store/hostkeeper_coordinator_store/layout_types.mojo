# =============================================================================
# layout_types.mojo -- the records of the lab's layout and the rules of its names.
# =============================================================================
#
# The port of the leaf types of crates/hostkeeper-coordinator/src/layout.rs: the limits, `Kind`, `Subject`, `Row`, `Rack`
# and `Placement` with their serde forms (a record read from a `serde_json::Value`, a record written as
# `serde_json::to_value` writes it), the rules of a name and of an id (`is_name`, `is_id`, `checked_subject`,
# `next_id`), and the text helpers the device rules use. The device and sled records are in layout_device.mojo and
# layout_sled.mojo, the layout itself in layout.mojo. A record's `id` (a placement's `subject`) is the key of the
# record and is not in its JSON (`#[serde(skip)]`).
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    req_string,
    req_u32,
    struct_object,
)
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.ordered import key_less

comptime MAX_ROWS: Int = 64
"""The most rows the layout holds."""
comptime MAX_RACKS: Int = 512
"""The most racks the layout holds."""
comptime MAX_PLACEMENTS: Int = 4096
"""The most placements the layout holds."""
comptime MAX_HEIGHT_U: UInt32 = 60
"""The most U a rack is high."""
comptime MAX_NAME_CHARS: Int = 32
"""The most characters of a row's or a rack's name."""
comptime MAX_SUBJECT_BYTES: Int = 128
"""The most bytes of a subject's id."""


# =============================================================================
# Small helpers.
# =============================================================================


def pad10(n: UInt64) -> String:
    """`n` in decimal, zero-padded to ten digits: texts of equal width compare as the numbers do."""
    var text = String(n)
    while text.byte_length() < 10:
        var prefixed = String("0") + text
        text = prefixed^
    return text^


def order_of(keys: List[String]) -> List[Int]:
    """The indexes of `keys` in the order of their bytes, equal keys in their given order (a stable sort)."""
    var order = List[Int]()
    for i in range(len(keys)):
        var at = len(order)
        while at > 0 and key_less(keys[i], keys[order[at - 1]]):
            at -= 1
        order.insert(at, i)
    return order^


def is_name(name: String) -> Bool:
    """Whether `name` is a cluster's name.

    It is 1 to `MAX_NAME_CHARS` characters of letters, digits, space, `.`, `_` and `-`, none of them leading or
    trailing space. (A byte past ASCII is no character of the set, so bytes count as characters.)
    """
    var bytes = name.as_bytes()
    var n = len(bytes)
    if n < 1 or n > MAX_NAME_CHARS:
        return False
    for i in range(n):
        var b = Int(bytes[i])
        var letter = (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
        var digit = b >= 48 and b <= 57
        if not (letter or digit or b == 32 or b == 46 or b == 95 or b == 45):
            return False
    return bytes[0] != 32 and bytes[n - 1] != 32


def is_id(id: String, prefix: String) -> Bool:
    """Whether `id` is an id the coordinator makes: `prefix-` and one to nine digits."""
    var lead = prefix + "-"
    if not id.startswith(lead):
        return False
    var bytes = id.as_bytes()
    var start = lead.byte_length()
    var digits = len(bytes) - start
    if digits < 1 or digits > 9:
        return False
    for i in range(start, len(bytes)):
        if bytes[i] < 48 or bytes[i] > 57:
            return False
    return True


def _parse_u64(text: String) -> Optional[UInt64]:
    """Rust's `text.parse::<u64>()`: an optional `+`, then digits that fit."""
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
        if value > (UInt64.max - digit) // 10:
            return Optional[UInt64]()
        value = value * 10 + digit
        i += 1
    return Optional[UInt64](value)


def number_after_dash(id: String) -> Optional[UInt64]:
    """The number an id ends in: what follows its last `-` read as a `u64` (`rsplit('-').next()` and `parse`)."""
    var bytes = id.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == 45:
            start = i + 1
    return _parse_u64(String(id[byte=start : id.byte_length()]))


def next_id(prefix: String, ids: List[String]) -> String:
    """The id after the highest of `ids`, which are all `prefix-<n>`: `prefix-<highest + 1>`, 1 for none."""
    var highest = UInt64(0)
    for i in range(len(ids)):
        var n = number_after_dash(ids[i])
        if n and n.value() > highest:
            highest = n.value()
    var next = highest
    if highest != UInt64.max:
        next = highest + 1
    return prefix + "-" + String(next)


def _is_white_space(cp: UInt32) -> Bool:
    """Rust's `char::is_whitespace` (the Unicode `White_Space` property)."""
    return (
        (cp >= 9 and cp <= 13)
        or cp == 0x20
        or cp == 0x85
        or cp == 0xA0
        or cp == 0x1680
        or (cp >= 0x2000 and cp <= 0x200A)
        or cp == 0x2028
        or cp == 0x2029
        or cp == 0x202F
        or cp == 0x205F
        or cp == 0x3000
    )


def _utf8_length(cp: UInt32) -> Int:
    """The bytes the code point `cp` takes in UTF-8."""
    if cp < 0x80:
        return 1
    if cp < 0x800:
        return 2
    if cp < 0x10000:
        return 3
    return 4


def trim_white_space(text: String) -> String:
    """`text` without the white space (as Rust's `str::trim` takes it) at either end."""
    var points = List[UInt32]()
    for c in text.codepoints():
        points.append(c.to_u32())
    var low = 0
    var high = len(points)
    while low < high and _is_white_space(points[low]):
        low += 1
    while high > low and _is_white_space(points[high - 1]):
        high -= 1
    var start = 0
    for i in range(low):
        start += _utf8_length(points[i])
    var stop = start
    for i in range(low, high):
        stop += _utf8_length(points[i])
    return String(text[byte=start:stop])


# =============================================================================
# Kind and Subject.
# =============================================================================


struct Kind(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a placement places: an enrolled host, by node id, or an inventory entry."""

    var _index: Int
    comptime HOST = Kind(0)
    comptime INVENTORY = Kind(1)

    def __init__(out self, index: Int):
        self._index = index

    def word(self) -> String:
        """The kind's spelling in a key: `host` or `inventory`."""
        if self._index == 0:
            return String("host")
        return String("inventory")

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.word())


struct Subject(Copyable, Equatable, Movable):
    """What is placed: a host or an inventory entry, by id (1 to `MAX_SUBJECT_BYTES` visible ASCII bytes)."""

    var kind: Kind
    var id: String

    def __init__(out self, kind: Kind, id: String):
        self.kind = kind
        self.id = id.copy()

    @staticmethod
    def unplaced() -> Subject:
        """The subject of a record read before its key is put on it: a host with no id (`unplaced()`)."""
        return Subject(Kind.HOST, String())

    def key(self) -> String:
        """The key the placement is kept under: `host:<id>` or `inventory:<id>`."""
        return self.kind.word() + ":" + self.id

    @staticmethod
    def of_key(key: String) raises LayoutError -> Subject:
        """The subject a key names (its id is not judged here: see `checked_subject`)."""
        var bytes = key.as_bytes()
        var colon = -1
        for i in range(len(bytes)):
            if bytes[i] == 58:
                colon = i
                break
        if colon < 0:
            raise LayoutError.invalid(String("the placement ") + key + ": not kind:id")
        var word = String(key[byte=0:colon])
        var id = String(key[byte = colon + 1 : key.byte_length()])
        if word == "host":
            return Subject(Kind.HOST, id)
        if word == "inventory":
            return Subject(Kind.INVENTORY, id)
        raise LayoutError.invalid(String("the placement ") + key + ": the kind is host or inventory")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.id == other.id

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def checked_subject(key: String) raises LayoutError -> Subject:
    """The subject a placement key names, its id checked: 1 to `MAX_SUBJECT_BYTES` visible ASCII bytes."""
    var subject = Subject.of_key(key)
    var bytes = subject.id.as_bytes()
    var visible = len(bytes) >= 1 and len(bytes) <= MAX_SUBJECT_BYTES
    if visible:
        for i in range(len(bytes)):
            if bytes[i] < 0x21 or bytes[i] > 0x7E:
                visible = False
                break
    if not visible:
        raise LayoutError.invalid(
            String("the placement ")
            + key
            + ": an id is 1 to "
            + String(MAX_SUBJECT_BYTES)
            + " visible ASCII bytes"
        )
    return subject^


# =============================================================================
# Row, Rack and Placement.
# =============================================================================


struct Row(Copyable, Equatable, Movable):
    """A row, as the layout keeps it. `id` (`row-<n>`) is the key of the record and is not in its JSON."""

    var id: String
    var number: UInt32
    """0, 1, 2, ...: the number shown."""

    def __init__(out self, id: String, number: UInt32):
        self.id = id.copy()
        self.number = number

    def __eq__(self, other: Self) -> Bool:
        return self.id == other.id and self.number == other.number

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_json(self, by_key: Bool) -> JsonValue:
        """The record as JSON: `{"number": n}`. `by_key` writes the members in key order (`serde_json::to_value`), not
        in field order (a layout written whole)."""
        var w = ObjectWriter(by_key)
        w.put_u32("number", self.number)
        return w^.build()


struct Rack(Copyable, Equatable, Movable):
    """A rack, as the layout keeps it. `id` (`rack-<n>`) is the key of the record and is not in its JSON."""

    var id: String
    var row: String
    """The id of the row it stands in."""
    var number: UInt32
    """0, 1, 2, ... within its row: the number shown."""
    var height_u: UInt32
    """How many U high it is."""

    def __init__(out self, id: String, row: String, number: UInt32, height_u: UInt32):
        self.id = id.copy()
        self.row = row.copy()
        self.number = number
        self.height_u = height_u

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.row == other.row
            and self.number == other.number
            and self.height_u == other.height_u
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_json(self, by_key: Bool) -> JsonValue:
        """The record as JSON: `row`, `number`, `height_u` (see `Row.to_json` for `by_key`)."""
        var w = ObjectWriter(by_key)
        w.put_string("row", self.row)
        w.put_u32("number", self.number)
        w.put_u32("height_u", self.height_u)
        return w^.build()


struct Placement(Copyable, Equatable, Movable):
    """A subject in a rack, as a coordinator before sleds kept it. `subject` is the key of the record and is not in its
    JSON."""

    var subject: Subject
    var rack: String
    """The id of the rack."""
    var u: UInt32
    """The lowest U it occupies (U 1 is the bottom)."""
    var height_u: UInt32
    """How many U it occupies."""

    def __init__(out self, subject: Subject, rack: String, u: UInt32, height_u: UInt32):
        self.subject = subject.copy()
        self.rack = rack.copy()
        self.u = u
        self.height_u = height_u

    def __eq__(self, other: Self) -> Bool:
        return (
            self.subject == other.subject
            and self.rack == other.rack
            and self.u == other.u
            and self.height_u == other.height_u
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_json(self, by_key: Bool) -> JsonValue:
        """The record as JSON: `rack`, `u`, `height_u` (see `Row.to_json` for `by_key`)."""
        var w = ObjectWriter(by_key)
        w.put_string("rack", self.rack)
        w.put_u32("u", self.u)
        w.put_u32("height_u", self.height_u)
        return w^.build()


def read_row(value: JsonValue) raises JsonError -> Row:
    """A row read from a `serde_json::Value` (a member it does not know is skipped)."""
    var obj = struct_object(value, "struct Row", "number", False)
    return Row(String(), req_u32(obj, "number", False))


def read_rack(value: JsonValue) raises JsonError -> Rack:
    """A rack read from a `serde_json::Value` (a member it does not know is skipped)."""
    var obj = struct_object(value, "struct Rack", "row number height_u", False)
    var row = req_string(obj, "row", False)
    var number = req_u32(obj, "number", False)
    var height_u = req_u32(obj, "height_u", False)
    return Rack(String(), row, number, height_u)


def read_placement(value: JsonValue) raises JsonError -> Placement:
    """A placement read from a `serde_json::Value`, its subject not yet set (`Subject.unplaced()`)."""
    var obj = struct_object(value, "struct Placement", "rack u height_u", False)
    var rack = req_string(obj, "rack", False)
    var u = req_u32(obj, "u", False)
    var height_u = req_u32(obj, "height_u", False)
    return Placement(Subject.unplaced(), rack, u, height_u)
