# =============================================================================
# _json.mojo -- serde_json's pretty layout, sorted objects (serde_json's `Map` is a `BTreeMap`) and the field readers of a
# serde derive, over komira's `json`.
# =============================================================================
#
# komira's `JsonValue` parses, keeps an object's members in the order they were set, and writes compact text; it has no
# pretty writer and no typed reader. The crate writes `placed.json` with `serde_json::to_vec_pretty` and reads it with
# `#[derive(Deserialize)]`:
#
#   * `to_pretty` writes the value as `to_vec_pretty` does: two spaces a level, `"key": value`, every member and element on a
#     line of its own, `{}` and `[]` for an empty object and array, no line feed at the end.
#   * `sort_keys` is a value with every object's members in the byte order of their keys, the last of a repeated key kept: what
#     `serde_json::Value` holds after it is parsed (its object is a `BTreeMap`).
#   * `member`, `string_of`, `bool_of`, `u64_of` and `string_array` read a member as a derive reads a field: a member of the
#     wrong type is `invalid type: <what it is>, expected <what was wanted>`.
#
# Deviations from serde_json: komira's parse message is its own, not serde_json's, and a message of a field names no line and
# column; a number keeps the text it was written with (serde_json writes a float with Rust's shortest form, so `1.50` is
# `1.5` there and stays `1.50` here; an integer is the same).
# =============================================================================

from json import (
    JSON_ARRAY,
    JSON_BOOL,
    JSON_NULL,
    JSON_NUMBER,
    JSON_OBJECT,
    JSON_STRING,
    JsonValue,
    parse_json_bytes,
    parse_uint64_text,
    write_json_string,
)

from hostkeeper_config import debug_str


struct JsonShape(Copyable, Equatable, Movable, Writable):
    """Why a text is not the value a derive reads: the message serde writes."""

    var message: String
    """The message."""

    def __init__(out self, message: String):
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


def _unexpected(value: JsonValue) -> String:
    """What `value` is, as serde's `Unexpected` writes it."""
    if value.kind == JSON_NULL:
        return "null"
    if value.kind == JSON_BOOL:
        return "boolean `" + String("true" if value.bool_val else "false") + "`"
    if value.kind == JSON_NUMBER:
        if value.is_integral_number():
            return "integer `" + value.text + "`"
        return "floating point `" + value.text + "`"
    if value.kind == JSON_STRING:
        return "string " + debug_str(value.text)
    if value.kind == JSON_ARRAY:
        return "sequence"
    return "map"


def invalid_type(value: JsonValue, expected: String) -> JsonShape:
    """`value` is not of the type `expected` (`a string`, `struct Tombstone`)."""
    return JsonShape("invalid type: " + _unexpected(value) + ", expected " + expected)


def parse(bytes: List[UInt8]) raises JsonShape -> JsonValue:
    """The JSON value `bytes` hold: `serde_json::from_slice::<Value>`."""
    try:
        return parse_json_bytes(bytes)
    except e:
        raise JsonShape(String(e))


def member(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """A copy of the member `key` of `obj`, `None` when it has none (the last of a repeated key, as `serde_json` keeps it)."""
    var at = -1
    for i in range(len(obj.obj_keys)):
        if obj.obj_keys[i] == key:
            at = i
    if at < 0:
        return None
    return Optional[JsonValue](obj.children[at].copy())


def expect_object(value: JsonValue, expected: String) raises JsonShape:
    """Fails unless `value` is an object; `expected` names what was wanted (`struct Tombstone`)."""
    if value.kind != JSON_OBJECT:
        raise invalid_type(value, expected)


def string_of(value: JsonValue) raises JsonShape -> String:
    """`value` as a string."""
    if value.kind != JSON_STRING:
        raise invalid_type(value, "a string")
    return value.text.copy()


def bool_of(value: JsonValue) raises JsonShape -> Bool:
    """`value` as a boolean."""
    if value.kind != JSON_BOOL:
        raise invalid_type(value, "a boolean")
    return value.bool_val


def u64_of(value: JsonValue) raises JsonShape -> UInt64:
    """`value` as an unsigned integer that fits 64 bits."""
    if value.kind != JSON_NUMBER or not value.is_integral_number():
        raise invalid_type(value, "u64")
    if value.text.startswith("-"):
        raise JsonShape("invalid value: " + _unexpected(value) + ", expected u64")
    try:
        return parse_uint64_text(value.text)
    except:
        raise invalid_type(JsonValue.from_number(value.text + ".0"), "u64")


def string_array(value: JsonValue) raises JsonShape -> List[String]:
    """`value` as an array of strings."""
    if value.kind != JSON_ARRAY:
        raise invalid_type(value, "a sequence")
    var out = List[String]()
    for i in range(len(value.children)):
        out.append(string_of(value.children[i]))
    return out^


def sort_keys(value: JsonValue) -> JsonValue:
    """`value` with the members of every object in the byte order of their keys, the last of a repeated key kept."""
    if value.kind == JSON_ARRAY:
        var out = JsonValue.empty_array()
        for i in range(len(value.children)):
            out.children.append(sort_keys(value.children[i]))
        return out^
    if value.kind != JSON_OBJECT:
        return value.copy()
    var order = List[Int]()
    for i in range(len(value.obj_keys)):
        # An insertion sort by key, after the members of an equal key that came before it (stable), so the last of a
        # repeated key is the last of its run.
        var at = len(order)
        while at > 0 and value.obj_keys[order[at - 1]] > value.obj_keys[i]:
            at -= 1
        order.insert(at, i)
    var out = JsonValue.empty_object()
    for k in range(len(order)):
        var last = k + 1 == len(order) or value.obj_keys[order[k + 1]] != value.obj_keys[order[k]]
        if last:
            out.obj_keys.append(value.obj_keys[order[k]].copy())
            out.children.append(sort_keys(value.children[order[k]]))
    return out^


def _indent(mut out: List[UInt8], depth: Int):
    for _ in range(depth * 2):
        out.append(UInt8(0x20))


def _pretty(value: JsonValue, depth: Int, mut out: List[UInt8]):
    """Appends `value` as `to_vec_pretty` writes it, at nesting `depth`."""
    if value.kind == JSON_OBJECT and len(value.children) > 0:
        out.append(UInt8(0x7B))
        out.append(UInt8(0x0A))
        for i in range(len(value.children)):
            _indent(out, depth + 1)
            write_json_string(out, value.obj_keys[i])
            out.append(UInt8(0x3A))
            out.append(UInt8(0x20))
            _pretty(value.children[i], depth + 1, out)
            if i + 1 < len(value.children):
                out.append(UInt8(0x2C))
            out.append(UInt8(0x0A))
        _indent(out, depth)
        out.append(UInt8(0x7D))
    elif value.kind == JSON_ARRAY and len(value.children) > 0:
        out.append(UInt8(0x5B))
        out.append(UInt8(0x0A))
        for i in range(len(value.children)):
            _indent(out, depth + 1)
            _pretty(value.children[i], depth + 1, out)
            if i + 1 < len(value.children):
                out.append(UInt8(0x2C))
            out.append(UInt8(0x0A))
        _indent(out, depth)
        out.append(UInt8(0x5D))
    else:
        value.write_to(out)


def to_pretty(value: JsonValue) -> List[UInt8]:
    """The bytes of `value` as `serde_json::to_vec_pretty` writes them."""
    var out = List[UInt8]()
    _pretty(value, 0, out)
    return out^


def to_pretty_text(value: JsonValue) -> String:
    """`value` as `serde_json::to_string_pretty` writes it."""
    var out = to_pretty(value)
    return String(unsafe_from_utf8=Span(out))


struct Extras(Copyable, Movable):
    """The keys of another writer, kept on rewrite: `serde_json::Map<String, Value>` of a `#[serde(flatten)]` field. Its keys
    are in the byte order of their names, and every value has its own objects sorted (`sort_keys`), as a `BTreeMap` holds
    them."""

    var _keys: List[String]
    var _values: List[JsonValue]

    def __init__(out self):
        self._keys = List[String]()
        self._values = List[JsonValue]()

    @staticmethod
    def unknown(obj: JsonValue, known: List[String]) -> Self:
        """The members of the object `obj` whose keys are not in `known`."""
        var rest = JsonValue.empty_object()
        for i in range(len(obj.obj_keys)):
            var is_known = False
            for key in known:
                if key == obj.obj_keys[i]:
                    is_known = True
            if not is_known:
                rest.obj_keys.append(obj.obj_keys[i].copy())
                rest.children.append(obj.children[i].copy())
        var sorted_rest = sort_keys(rest)
        var out = Self()
        out._keys = sorted_rest.obj_keys.copy()
        out._values = sorted_rest.children.copy()
        return out^

    def keys(self) -> List[String]:
        """The keys, in the byte order of their names."""
        return self._keys.copy()

    def get(self, key: String) -> Optional[JsonValue]:
        """A copy of the value of `key`, `None` when there is none."""
        for i in range(len(self._keys)):
            if self._keys[i] == key:
                return Optional[JsonValue](self._values[i].copy())
        return None

    def json(self, key: String) -> Optional[String]:
        """The compact text of the value of `key`, `None` when there is none."""
        var found = self.get(key)
        if not found:
            return None
        return Optional[String](found.value().serialize())

    def set(mut self, key: String, value: JsonValue):
        """Makes `key` hold `value`, in its place in the order of the keys."""
        var at = len(self._keys)
        while at > 0 and self._keys[at - 1] >= key:
            at -= 1
        if at < len(self._keys) and self._keys[at] == key:
            self._values[at] = sort_keys(value)
            return
        self._keys.insert(at, key.copy())
        self._values.insert(at, sort_keys(value))

    def append_to(self, mut obj: JsonValue):
        """Appends every member to the object `obj`, in the order of the keys."""
        for i in range(len(self._keys)):
            obj.obj_keys.append(self._keys[i].copy())
            obj.children.append(self._values[i].copy())

    def __eq__(self, other: Self) -> Bool:
        if len(self._keys) != len(other._keys):
            return False
        for i in range(len(self._keys)):
            if self._keys[i] != other._keys[i] or self._values[i].serialize() != other._values[i].serialize():
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
