# =============================================================================
# _json.mojo -- serde_json's pretty layout, and the field readers of a serde
# derive, over komira's `json`.
# =============================================================================
#
# komira's `JsonValue` parses, keeps an object's members in the order they
# were set, and writes compact text; it has no pretty writer and no typed
# reader. The crate writes its step record with `serde_json::to_vec_pretty`
# and reads its records and stamps with `#[derive(Deserialize)]`:
#
#   * `to_pretty` writes the value as `to_vec_pretty` does: two spaces a level,
#     `"key": value`, every member and element on a line of its own, `{}` and
#     `[]` for an empty object and array, no line feed at the end. The compact
#     form is `JsonValue.serialize()`.
#   * `req_*` and `opt_*` read one member of an object as a derive reads a field:
#     a required one that is absent is `missing field \`name\``, a member of the
#     wrong type is `invalid type: <what it is>, expected <what was wanted>`,
#     a number out of range is `invalid value: integer \`n\`, expected u32`; an
#     optional one that is absent or `null` is none.
#
# Deviations from serde_json: komira's parse message is its own, not
# serde_json's; a number of the wrong kind is described by its source text
# (serde prints a float with Rust's `Display`); an integer that does not fit
# 64 bits is described as a floating point number, as serde_json reads it; an
# object that names a member twice reads its first (serde refuses a derive that
# names a field twice, and a plain `Value` keeps the last).
# =============================================================================

from json import (
    JSON_ARRAY,
    JSON_BOOL,
    JSON_NULL,
    JSON_NUMBER,
    JSON_OBJECT,
    JSON_STRING,
    JsonValue,
    parse_int64_text,
    parse_json_value,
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

    @staticmethod
    def syntax(why: String) -> Self:
        """The text is not JSON; `why` is komira's message."""
        return Self(why)

    @staticmethod
    def missing(field: String) -> Self:
        """The object has no member `field`."""
        return Self("missing field `" + field + "`")

    @staticmethod
    def invalid_type(value: JsonValue, expected: String) -> Self:
        """`value` is not of the type `expected` (`a string`, `u64`, `struct Stamp`)."""
        return Self("invalid type: " + _unexpected(value) + ", expected " + expected)

    @staticmethod
    def invalid_value(value: JsonValue, expected: String) -> Self:
        """`value` is the right type but out of the range of `expected` (`u32`)."""
        return Self("invalid value: " + _unexpected(value) + ", expected " + expected)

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


def parse(text: String) raises JsonShape -> JsonValue:
    """The JSON value `text` holds: `serde_json::from_str::<Value>`."""
    try:
        return parse_json_value(text)
    except e:
        raise JsonShape.syntax(String(e))


def expect_object(value: JsonValue, expected: String) raises JsonShape:
    """Fails unless `value` is an object; `expected` names what was wanted (`struct Stamp`)."""
    if value.kind != JSON_OBJECT:
        raise JsonShape.invalid_type(value, expected)


def _member(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """A copy of the member `key` of `obj`, `None` when it has none."""
    for i in range(len(obj.obj_keys)):
        if obj.obj_keys[i] == key:
            return Optional[JsonValue](obj.children[i].copy())
    return None


def _present(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """The member `key` of `obj` unless it is absent or `null`."""
    var member = _member(obj, key)
    if member and member.value().kind == JSON_NULL:
        return None
    return member^


def _string_of(value: JsonValue) raises JsonShape -> String:
    if value.kind != JSON_STRING:
        raise JsonShape.invalid_type(value, "a string")
    return value.text.copy()


def _bool_of(value: JsonValue) raises JsonShape -> Bool:
    if value.kind != JSON_BOOL:
        raise JsonShape.invalid_type(value, "a boolean")
    return value.bool_val


def _u64_of(value: JsonValue, name: String) raises JsonShape -> UInt64:
    """`value` as an unsigned integer that is to fit `name` (`u64`)."""
    if value.kind != JSON_NUMBER or not value.is_integral_number():
        raise JsonShape.invalid_type(value, name)
    if value.text.startswith("-"):
        raise JsonShape.invalid_value(value, name)
    try:
        return parse_uint64_text(value.text)
    except:
        raise JsonShape.invalid_type(_as_float(value), name)


def _as_float(value: JsonValue) -> JsonValue:
    """`value` with a fraction, which is how serde_json reads an integer that does not fit 64 bits."""
    return JsonValue.from_number(value.text + ".0")


def _u32_of(value: JsonValue) raises JsonShape -> UInt32:
    var n = _u64_of(value, "u32")
    if n > UInt64(4294967295):
        raise JsonShape.invalid_value(value, "u32")
    return UInt32(n)


def _i32_of(value: JsonValue) raises JsonShape -> Int32:
    if value.kind != JSON_NUMBER or not value.is_integral_number():
        raise JsonShape.invalid_type(value, "i32")
    var n: Int64
    try:
        n = parse_int64_text(value.text)
    except:
        raise JsonShape.invalid_type(_as_float(value), "i32")
    if n < Int64(-2147483648) or n > Int64(2147483647):
        raise JsonShape.invalid_value(value, "i32")
    return Int32(n)


def req_string(obj: JsonValue, key: String) raises JsonShape -> String:
    """The string member `key`; absent is `missing field`."""
    var member = _member(obj, key)
    if not member:
        raise JsonShape.missing(key)
    return _string_of(member.value())


def opt_string(obj: JsonValue, key: String) raises JsonShape -> Optional[String]:
    """The string member `key`; absent or `null` is none."""
    var member = _present(obj, key)
    if not member:
        return None
    return Optional[String](_string_of(member.value()))


def req_bool(obj: JsonValue, key: String) raises JsonShape -> Bool:
    """The boolean member `key`; absent is `missing field`."""
    var member = _member(obj, key)
    if not member:
        raise JsonShape.missing(key)
    return _bool_of(member.value())


def opt_bool(obj: JsonValue, key: String) raises JsonShape -> Optional[Bool]:
    """The boolean member `key`; absent or `null` is none."""
    var member = _present(obj, key)
    if not member:
        return None
    return Optional[Bool](_bool_of(member.value()))


def req_u64(obj: JsonValue, key: String) raises JsonShape -> UInt64:
    """The member `key` as a `u64`; absent is `missing field`."""
    var member = _member(obj, key)
    if not member:
        raise JsonShape.missing(key)
    return _u64_of(member.value(), "u64")


def opt_u64(obj: JsonValue, key: String) raises JsonShape -> Optional[UInt64]:
    """The member `key` as a `u64`; absent or `null` is none."""
    var member = _present(obj, key)
    if not member:
        return None
    return Optional[UInt64](_u64_of(member.value(), "u64"))


def req_u32(obj: JsonValue, key: String) raises JsonShape -> UInt32:
    """The member `key` as a `u32`; absent is `missing field`, one above 4294967295 is `invalid value`."""
    var member = _member(obj, key)
    if not member:
        raise JsonShape.missing(key)
    return _u32_of(member.value())


def opt_u32(obj: JsonValue, key: String) raises JsonShape -> Optional[UInt32]:
    """The member `key` as a `u32`; absent or `null` is none."""
    var member = _present(obj, key)
    if not member:
        return None
    return Optional[UInt32](_u32_of(member.value()))


def req_i32(obj: JsonValue, key: String) raises JsonShape -> Int32:
    """The member `key` as an `i32`; absent is `missing field`, one out of range is `invalid value`."""
    var member = _member(obj, key)
    if not member:
        raise JsonShape.missing(key)
    return _i32_of(member.value())


def opt_i32(obj: JsonValue, key: String) raises JsonShape -> Optional[Int32]:
    """The member `key` as an `i32`; absent or `null` is none."""
    var member = _present(obj, key)
    if not member:
        return None
    return Optional[Int32](_i32_of(member.value()))


def req_object(obj: JsonValue, key: String, expected: String) raises JsonShape -> JsonValue:
    """The object member `key`; `expected` names the struct it is read as (`struct Progress`)."""
    var member = _member(obj, key)
    if not member:
        raise JsonShape.missing(key)
    expect_object(member.value(), expected)
    return member.take()


def opt_object(obj: JsonValue, key: String, expected: String) raises JsonShape -> Optional[JsonValue]:
    """The object member `key`; absent or `null` is none."""
    var member = _present(obj, key)
    if not member:
        return None
    expect_object(member.value(), expected)
    return member^


def req_array(obj: JsonValue, key: String) raises JsonShape -> JsonValue:
    """The array member `key`; absent is `missing field`."""
    var member = _member(obj, key)
    if not member:
        raise JsonShape.missing(key)
    if member.value().kind != JSON_ARRAY:
        raise JsonShape.invalid_type(member.value(), "a sequence")
    return member.take()


def opt_array(obj: JsonValue, key: String) raises JsonShape -> Optional[JsonValue]:
    """The array member `key`; absent or `null` is none."""
    var member = _present(obj, key)
    if not member:
        return None
    if member.value().kind != JSON_ARRAY:
        raise JsonShape.invalid_type(member.value(), "a sequence")
    return member^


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
