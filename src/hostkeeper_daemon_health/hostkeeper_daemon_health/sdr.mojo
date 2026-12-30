# =============================================================================
# sdr.mojo -- the BMC's sensor data records, decoded only for the names of the sensors.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/sdr.rs (IPMI 2.0 section 43): each sensor's name, by the sensor's owner, logical
# unit and number, which a SEL entry carries (`SensorNames`). Pure: `sel_source` asks the BMC.
#
# A full sensor record (type 0x01), a compact one (0x02) and an event-only one (0x03) name a sensor; every other type is passed
# over. A name is read when its type/length byte says 8-bit ASCII and Latin-1 (bits 7:6 are 11b); a name in another encoding
# (Unicode, BCD plus, 6-bit packed ASCII) is passed over, so its sensor is named by its type and number instead.
#
# Deviations from the Rust:
#   * `SensorNames` (a `BTreeMap` keyed by owner, unit and number) is a list kept in key order; `name` gives an owned `String`.
#   * A name is a `String` of UTF-8: each Latin-1 byte is the character of that code point, as `char::from(u8)` makes it,
#     and the name is trimmed of Unicode white space (U+0085 and U+00A0 included) as `str::trim` does.
#   * `SdrInfo` and `SensorNames` have `Equatable`, which the tests and the reader compare by.
# =============================================================================

from hostkeeper_steps._text import trim

comptime NAMED_FULL: UInt8 = 0x01
"""The record type of a full sensor record."""
comptime NAMED_COMPACT: UInt8 = 0x02
"""The record type of a compact sensor record."""
comptime NAMED_EVENT_ONLY: UInt8 = 0x03
"""The record type of an event-only record."""

comptime OWNER: Int = 5
"""The offset of the sensor owner id."""
comptime OWNER_LUN: Int = 6
"""The offset of the owner's logical unit."""
comptime NUMBER: Int = 7
"""The offset of the sensor number."""


def _name_offset(kind: UInt8) -> Int:
    """The offset of the id string's type/length byte of a record of type `kind`; -1 for a type that names no sensor."""
    if kind == NAMED_FULL:
        return 47
    if kind == NAMED_COMPACT:
        return 31
    if kind == NAMED_EVENT_ONLY:
        return 16
    return -1


struct SdrInfo(Copyable, Equatable, Movable, Writable):
    """What `Get SDR Repository Info` answered that says the records changed: their most recent addition and erase."""

    var added: UInt32
    var erased: UInt32

    def __init__(out self, added: UInt32, erased: UInt32):
        self.added = added
        self.erased = erased

    def __eq__(self, other: Self) -> Bool:
        return self.added == other.added and self.erased == other.erased

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's `Debug` text: `SdrInfo { added: 1, erased: 2 }`."""
        writer.write("SdrInfo { added: ", self.added, ", erased: ", self.erased, " }")


def le_u32(data: List[UInt8], at: Int) -> UInt32:
    """The little-endian 32-bit word of `data` at `at`."""
    return (
        UInt32(data[at])
        | (UInt32(data[at + 1]) << 8)
        | (UInt32(data[at + 2]) << 16)
        | (UInt32(data[at + 3]) << 24)
    )


def parse_info(data: List[UInt8]) -> Optional[SdrInfo]:
    """The response data of `Get SDR Repository Info` (version, record count, free space, the most recent addition and erase,
    the operations supported) read; none when shorter than its 14 bytes."""
    if len(data) < 14:
        return Optional[SdrInfo]()
    return Optional[SdrInfo](SdrInfo(le_u32(data, 5), le_u32(data, 9)))


struct _Named(Copyable, Movable):
    var owner: UInt8
    var lun: UInt8
    var number: UInt8
    var name: String

    def __init__(out self, owner: UInt8, lun: UInt8, number: UInt8, name: String):
        self.owner = owner
        self.lun = lun
        self.number = number
        self.name = name.copy()

    def key(self) -> Int:
        return (Int(self.owner) << 16) | (Int(self.lun) << 8) | Int(self.number)


struct SensorNames(Copyable, Equatable, Movable):
    """The sensors' names: by the owner id (the SEL generator id's first byte), the owner's logical unit and the sensor
    number."""

    var _names: List[_Named]
    """The names, in the order of their keys."""

    def __init__(out self):
        self._names = List[_Named]()

    def is_empty(self) -> Bool:
        """Whether no sensor is named."""
        return len(self._names) == 0

    def count(self) -> Int:
        """How many sensors are named."""
        return len(self._names)

    def add(mut self, bytes: List[UInt8]) -> Bool:
        """Keeps the name the record `bytes` gives its sensor; false when it gives none (a type that names no sensor, a name in
        another encoding, a record cut short)."""
        if len(bytes) <= 3:
            return False
        var at = _name_offset(bytes[3])
        if at < 0:
            return False
        if len(bytes) <= at:
            return False
        var code = bytes[at]
        if (code >> 6) != 0b11:
            return False
        var length = Int(code & 0x1F)
        if len(bytes) < at + 1 + length:
            return False
        var utf8 = List[UInt8]()
        for i in range(at + 1, at + 1 + length):
            var b = bytes[i]
            if b == 0:
                break
            if b < 0x80:
                utf8.append(b)
            else:
                utf8.append(UInt8(0xC0) | (b >> 6))
                utf8.append(UInt8(0x80) | (b & 0x3F))
        var name = trim(String(unsafe_from_utf8=Span(utf8)))
        if name.byte_length() == 0:
            return False
        self._insert(_Named(bytes[OWNER], bytes[OWNER_LUN] & 0x03, bytes[NUMBER], name))
        return True

    def _insert(mut self, var named: _Named):
        var key = named.key()
        var i = 0
        while i < len(self._names) and self._names[i].key() < key:
            i += 1
        if i < len(self._names) and self._names[i].key() == key:
            self._names[i] = named^
        else:
            self._names.insert(i, named^)

    def name(self, owner: UInt8, lun: UInt8, number: UInt8) -> Optional[String]:
        """The name of the sensor `number` of the owner `owner` on its logical unit `lun`; that of the same owner and number on
        another unit (the first by unit) when none is named on `lun`."""
        var wanted = (Int(owner) << 16) | (Int(lun) << 8) | Int(number)
        for i in range(len(self._names)):
            if self._names[i].key() == wanted:
                return Optional[String](self._names[i].name.copy())
        for i in range(len(self._names)):
            if self._names[i].owner == owner and self._names[i].number == number:
                return Optional[String](self._names[i].name.copy())
        return Optional[String]()

    def __eq__(self, other: Self) -> Bool:
        if len(self._names) != len(other._names):
            return False
        for i in range(len(self._names)):
            if self._names[i].key() != other._names[i].key() or self._names[i].name != other._names[i].name:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
