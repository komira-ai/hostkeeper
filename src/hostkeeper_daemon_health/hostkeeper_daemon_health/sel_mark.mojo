# =============================================================================
# sel_mark.mojo -- what the SEL source remembers across a restart of the daemon: its mark in the state file.
# =============================================================================
#
# The port of `SelMark` and `Bucket` of crates/hostkeeper-daemon/src/sel_source.rs, with their serde JSON: what the reader must
# remember is the source's mark in the state file, its own JSON: whether the SEL was ever read, its count, last addition and
# erase, the last record id read, the conditions not yet deasserted, the hours of corrected errors not yet over, and the open
# `bmc_missing` assertion. A read that changes none of it and makes no record leaves the mark as it was.
#
# The text is what `serde_json::to_string` writes for the Rust struct, byte for byte (the fields in the order of the struct,
# the two maps in the order of their keys, a string escaped as serde_json escapes it), and what the reader accepts is what
# `serde_json::from_str` reads into it (`#[serde(default)]` on both structs: a field that is absent is its default, an unknown
# one is passed over, one of the wrong type or out of its range fails the whole read, which the reader takes as no mark).
#
# Deviations from the Rust:
#   * The two `BTreeMap`s are lists kept in the byte order of their keys (`open_ids`, `corrected`), with the operations the
#     reader uses (`open_insert`, `open_remove`, `open_pop_first`, `corrected_take`, `corrected_index`).
#   * A member named twice reads its first (serde's derive refuses the text).
#   * An integer written with a fraction or an exponent (`3.0`, `1e2`) is refused, as serde_json refuses it for an integer field.
# =============================================================================

from json import (
    JSON_BOOL,
    JSON_NULL,
    JSON_NUMBER,
    JSON_OBJECT,
    JSON_STRING,
    JsonValue,
    parse_int64_text,
    parse_json_value,
    parse_uint64_text,
)

from hostkeeper_steps._json import JsonShape


def _less(a: String, b: String) -> Bool:
    """Whether the bytes of `a` sort before those of `b`: the order of a `BTreeMap<String, _>`."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = len(x) if len(x) < len(y) else len(y)
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def json_string(text: String) -> String:
    """`text` as a JSON string as `serde_json` writes it: `"` and `\\` escaped, `\\n`, `\\r`, `\\t`, `\\b` and `\\f` as such,
    any other control character as `\\u00xx`, everything else (UTF-8 included) as it is."""
    var digits = String("0123456789abcdef")
    var hexdigits = digits.as_bytes()
    var out = List[UInt8]()
    out.append(UInt8(ord('"')))
    for b in text.as_bytes():
        if b == UInt8(ord('"')):
            out.append(UInt8(ord("\\")))
            out.append(UInt8(ord('"')))
        elif b == UInt8(ord("\\")):
            out.append(UInt8(ord("\\")))
            out.append(UInt8(ord("\\")))
        elif b == 0x0A:
            out.append(UInt8(ord("\\")))
            out.append(UInt8(ord("n")))
        elif b == 0x0D:
            out.append(UInt8(ord("\\")))
            out.append(UInt8(ord("r")))
        elif b == 0x09:
            out.append(UInt8(ord("\\")))
            out.append(UInt8(ord("t")))
        elif b == 0x08:
            out.append(UInt8(ord("\\")))
            out.append(UInt8(ord("b")))
        elif b == 0x0C:
            out.append(UInt8(ord("\\")))
            out.append(UInt8(ord("f")))
        elif b < 0x20:
            out.append(UInt8(ord("\\")))
            out.append(UInt8(ord("u")))
            out.append(UInt8(ord("0")))
            out.append(UInt8(ord("0")))
            out.append(hexdigits[Int(b >> 4)])
            out.append(hexdigits[Int(b & 0x0F)])
        else:
            out.append(b)
    out.append(UInt8(ord('"')))
    return String(unsafe_from_utf8=Span(out))


struct Bucket(Copyable, Equatable, Movable):
    """The corrected errors of one subject in one hour."""

    var hour: UInt64
    """The hour's first second; 0 for entries whose time the BMC does not know."""
    var erased: UInt32
    var first_id: UInt16
    var count: UInt64
    var time_unix: UInt64
    var component: Int
    """The `HardwareComponent`'s number (an `i32`)."""
    var code: String
    var subject: String
    var counted: String
    """The plural its count is told in."""
    var raw: String

    def __init__(out self):
        self.hour = 0
        self.erased = 0
        self.first_id = 0
        self.count = 0
        self.time_unix = 0
        self.component = 0
        self.code = String()
        self.subject = String()
        self.counted = String()
        self.raw = String()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.hour == other.hour
            and self.erased == other.erased
            and self.first_id == other.first_id
            and self.count == other.count
            and self.time_unix == other.time_unix
            and self.component == other.component
            and self.code == other.code
            and self.subject == other.subject
            and self.counted == other.counted
            and self.raw == other.raw
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_json(self) -> String:
        """The bucket as `serde_json::to_string` writes it."""
        return (
            '{"hour":'
            + String(self.hour)
            + ',"erased":'
            + String(self.erased)
            + ',"first_id":'
            + String(self.first_id)
            + ',"count":'
            + String(self.count)
            + ',"time_unix":'
            + String(self.time_unix)
            + ',"component":'
            + String(self.component)
            + ',"code":'
            + json_string(self.code)
            + ',"subject":'
            + json_string(self.subject)
            + ',"counted":'
            + json_string(self.counted)
            + ',"raw":'
            + json_string(self.raw)
            + "}"
        )


def _member(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """A copy of the first member `key` of the object `obj`, none when it has none."""
    for i in range(len(obj.obj_keys)):
        if obj.obj_keys[i] == key:
            return Optional[JsonValue](obj.children[i].copy())
    return Optional[JsonValue]()


def _unsigned(value: JsonValue, name: String, max: UInt64) raises JsonShape -> UInt64:
    """`value` as an unsigned integer of the type `name` that holds at most `max`."""
    if value.kind != JSON_NUMBER or not value.is_integral_number():
        raise JsonShape.invalid_type(value, name)
    if value.text.startswith("-"):
        raise JsonShape.invalid_value(value, name)
    var n = UInt64(0)
    try:
        n = parse_uint64_text(value.text)
    except:
        raise JsonShape.invalid_type(value, name)
    if n > max:
        raise JsonShape.invalid_value(value, name)
    return n


def _text(value: JsonValue) raises JsonShape -> String:
    if value.kind != JSON_STRING:
        raise JsonShape.invalid_type(value, "a string")
    return value.text.copy()


def _u64_or(obj: JsonValue, key: String, name: String, max: UInt64) raises JsonShape -> UInt64:
    var member = _member(obj, key)
    if not member:
        return 0
    return _unsigned(member.value(), name, max)


def _string_or(obj: JsonValue, key: String) raises JsonShape -> String:
    var member = _member(obj, key)
    if not member:
        return String()
    return _text(member.value())


def _object_of(value: JsonValue, name: String) raises JsonShape:
    if value.kind != JSON_OBJECT:
        raise JsonShape.invalid_type(value, name)


def bucket_from_value(value: JsonValue) raises JsonShape -> Bucket:
    """The bucket `value` holds, read as `#[serde(default)]` reads a `Bucket`."""
    _object_of(value, "struct Bucket")
    var bucket = Bucket()
    bucket.hour = _u64_or(value, "hour", "u64", UInt64.max)
    bucket.erased = UInt32(_u64_or(value, "erased", "u32", UInt64(UInt32.max)))
    bucket.first_id = UInt16(_u64_or(value, "first_id", "u16", UInt64(UInt16.max)))
    bucket.count = _u64_or(value, "count", "u64", UInt64.max)
    bucket.time_unix = _u64_or(value, "time_unix", "u64", UInt64.max)
    var component = _member(value, "component")
    if component:
        var number = component.value().copy()
        if number.kind != JSON_NUMBER or not number.is_integral_number():
            raise JsonShape.invalid_type(number, "i32")
        var n = Int64(0)
        try:
            n = parse_int64_text(number.text)
        except:
            raise JsonShape.invalid_type(number, "i32")
        if n < Int64(-2147483648) or n > Int64(2147483647):
            raise JsonShape.invalid_value(number, "i32")
        bucket.component = Int(n)
    bucket.code = _string_or(value, "code")
    bucket.subject = _string_or(value, "subject")
    bucket.counted = _string_or(value, "counted")
    bucket.raw = _string_or(value, "raw")
    return bucket^


struct SelMark(Copyable, Equatable, Movable):
    """The SEL source's mark in the state file."""

    var sel_read: Bool
    """Whether the SEL was read on this host, `Get SEL Info` answered."""
    var entries: UInt16
    """The SEL's count when it was last read whole."""
    var added: UInt32
    """The SEL's last addition when it was last read whole."""
    var erased: UInt32
    """The SEL's last erase when it was last read whole."""
    var last_id: Optional[UInt16]
    """The last record id read."""
    var open_keys: List[String]
    """The conditions not yet deasserted (`Decoded.condition`), in key order ..."""
    var open_ids: List[String]
    """... each with the `event_id` of its assertion."""
    var corrected_keys: List[String]
    """The corrected errors of an hour not yet over, by code and subject, in key order ..."""
    var corrected: List[Bucket]
    """... each with its bucket."""
    var missing: String
    """The `event_id` of the `bmc_missing` assertion not yet deasserted; empty when none."""

    def __init__(out self):
        self.sel_read = False
        self.entries = 0
        self.added = 0
        self.erased = 0
        self.last_id = Optional[UInt16]()
        self.open_keys = List[String]()
        self.open_ids = List[String]()
        self.corrected_keys = List[String]()
        self.corrected = List[Bucket]()
        self.missing = String()

    def open_index(self, key: String) -> Int:
        """Where the condition `key` is open; -1 when it is not."""
        for i in range(len(self.open_keys)):
            if self.open_keys[i] == key:
                return i
        return -1

    def open_insert(mut self, key: String, event_id: String):
        """Opens the condition `key` under the assertion `event_id` (the one open under `key` is replaced)."""
        var at = self.open_index(key)
        if at >= 0:
            self.open_ids[at] = event_id.copy()
            return
        var i = 0
        while i < len(self.open_keys) and _less(self.open_keys[i], key):
            i += 1
        self.open_keys.insert(i, key.copy())
        self.open_ids.insert(i, event_id.copy())

    def open_remove(mut self, key: String) -> Optional[String]:
        """Closes the condition `key`: the `event_id` of its assertion, none when it was not open."""
        var at = self.open_index(key)
        if at < 0:
            return Optional[String]()
        var id = self.open_ids[at].copy()
        _ = self.open_keys.pop(at)
        _ = self.open_ids.pop(at)
        return Optional[String](id^)

    def open_pop_first(mut self):
        """Forgets the first open condition by key."""
        _ = self.open_keys.pop(0)
        _ = self.open_ids.pop(0)

    def corrected_index(self, key: String) -> Int:
        """Where the hour of corrected errors `key` is open; -1 when it is not."""
        for i in range(len(self.corrected_keys)):
            if self.corrected_keys[i] == key:
                return i
        return -1

    def corrected_take(mut self, key: String) -> Optional[Bucket]:
        """Takes the hour of corrected errors `key` out; none when it is not open."""
        var at = self.corrected_index(key)
        if at < 0:
            return Optional[Bucket]()
        var bucket = self.corrected[at].copy()
        _ = self.corrected_keys.pop(at)
        _ = self.corrected.pop(at)
        return Optional[Bucket](bucket^)

    def corrected_insert(mut self, key: String, var bucket: Bucket):
        """Opens an hour of corrected errors under `key` (the one open under it is replaced)."""
        var at = self.corrected_index(key)
        if at >= 0:
            self.corrected[at] = bucket^
            return
        var i = 0
        while i < len(self.corrected_keys) and _less(self.corrected_keys[i], key):
            i += 1
        self.corrected_keys.insert(i, key.copy())
        self.corrected.insert(i, bucket^)

    def __eq__(self, other: Self) -> Bool:
        if (
            self.sel_read != other.sel_read
            or self.entries != other.entries
            or self.added != other.added
            or self.erased != other.erased
            or self.missing != other.missing
        ):
            return False
        if Bool(self.last_id) != Bool(other.last_id):
            return False
        if Bool(self.last_id) and self.last_id.value() != other.last_id.value():
            return False
        if self.open_keys != other.open_keys or self.open_ids != other.open_ids:
            return False
        if self.corrected_keys != other.corrected_keys or len(self.corrected) != len(other.corrected):
            return False
        for i in range(len(self.corrected)):
            if self.corrected[i] != other.corrected[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_json(self) -> String:
        """The mark as `serde_json::to_string` writes it."""
        var text = String('{"sel_read":') + String("true" if self.sel_read else "false")
        text += ',"entries":' + String(self.entries)
        text += ',"added":' + String(self.added)
        text += ',"erased":' + String(self.erased)
        text += ',"last_id":' + (String(self.last_id.value()) if self.last_id else String("null"))
        text += ',"open":{'
        for i in range(len(self.open_keys)):
            if i > 0:
                text += ","
            text += json_string(self.open_keys[i]) + ":" + json_string(self.open_ids[i])
        text += '},"corrected":{'
        for i in range(len(self.corrected_keys)):
            if i > 0:
                text += ","
            text += json_string(self.corrected_keys[i]) + ":" + self.corrected[i].to_json()
        text += '},"missing":' + json_string(self.missing) + "}"
        return text^

    @staticmethod
    def from_value(value: JsonValue) raises JsonShape -> SelMark:
        """The mark `value` holds, read as `#[serde(default)]` reads a `SelMark`."""
        _object_of(value, "struct SelMark")
        var mark = SelMark()
        var sel_read = _member(value, "sel_read")
        if sel_read:
            if sel_read.value().kind != JSON_BOOL:
                raise JsonShape.invalid_type(sel_read.value(), "a boolean")
            mark.sel_read = sel_read.value().bool_val
        mark.entries = UInt16(_u64_or(value, "entries", "u16", UInt64(UInt16.max)))
        mark.added = UInt32(_u64_or(value, "added", "u32", UInt64(UInt32.max)))
        mark.erased = UInt32(_u64_or(value, "erased", "u32", UInt64(UInt32.max)))
        var last_id = _member(value, "last_id")
        if last_id and last_id.value().kind != JSON_NULL:
            mark.last_id = Optional[UInt16](UInt16(_unsigned(last_id.value(), "u16", UInt64(UInt16.max))))
        var open = _member(value, "open")
        if open:
            var map = open.value().copy()
            _object_of(map, "a map")
            for i in range(len(map.obj_keys)):
                mark.open_insert(map.obj_keys[i], _text(map.children[i]))
        var corrected = _member(value, "corrected")
        if corrected:
            var map = corrected.value().copy()
            _object_of(map, "a map")
            for i in range(len(map.obj_keys)):
                mark.corrected_insert(map.obj_keys[i], bucket_from_value(map.children[i]))
        mark.missing = _string_or(value, "missing")
        return mark^

    @staticmethod
    def parse(text: String) -> Optional[SelMark]:
        """The mark `text` holds; none when it is not JSON of that shape (what `serde_json::from_str(..).ok()` gives)."""
        var value: JsonValue
        try:
            value = parse_json_value(text)
        except:
            return Optional[SelMark]()
        try:
            return Optional[SelMark](SelMark.from_value(value))
        except:
            return Optional[SelMark]()
