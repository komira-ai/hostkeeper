# =============================================================================
# _json.mojo -- reading and writing the JSON the store keeps, as serde does.
# =============================================================================
#
# The records of the store (the desired state, the operations state, the accounts, the layout, the audit lines) are
# JSON written and read by serde in the Rust crate. These helpers are the rules serde's derived readers and writers
# apply, which every record module of this package shares. It is the approach of hostkeeper_wire's private
# `_json_read.mojo`, copied (another package's private module is not imported) and extended with the writers.
#
# Reading:
#   - A struct reads an object. A member it does not know is skipped, unless the type denies unknown fields
#     (`deny_unknown`: ``unknown field `x`, expected one of `a`, `b` ``). A field named twice is refused (``duplicate
#     field `x` ``) when `strict` (serde reading the document itself), and is its last value when not (serde reading a
#     `serde_json::Value`).
#   - A field that is not an `Option` and has no default is required (``missing field `x` ``); an `Option` field that
#     is absent or `null` is none (`present`, `opt_*`); a field with `#[serde(default)]` is its default when absent
#     (`*_or`).
#   - A `u64` or `u32` is a JSON number written as digits alone: no sign, no fraction, no exponent, and no more than
#     the type holds (`read_u64`, `read_u32`).
#   - A refusal is a `JsonError`; its text is serde's, without the line and column serde_json appends.
#
# Writing:
#   - `ObjectWriter(False)` writes a struct: its members come out in the order they are put, which is the order of
#     the Rust struct's fields (serde writes them in declaration order). `ObjectWriter(True)` writes a `BTreeMap`: its
#     members come out in the order of the bytes of their keys, whatever the order they are put in (a key put twice is
#     its last value).
#   - `skip_serializing_if` is `put_some` (an `Option`'s `is_none`) and `put_unless_empty` (a `Vec`'s or map's
#     `is_empty`); an `Option` without it is `put_nullable` (`null` for none).
#   - `write_text` is serde_json's compact text (`serde_json::to_string`); komira's writer escapes as serde_json does
#     (`\"`, `\\`, `\n`, `\r`, `\t`, `\b`, `\f`, other controls as `\u00xx`; other characters as they are).
# =============================================================================

from json import JsonValue, parse_json_value

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store.ordered import key_less


struct JsonError(Copyable, Equatable, Movable, Writable):
    """Why JSON is not the value it was read as: serde's words for a document of the wrong shape (without line and
    column), komira's text for a document that is not JSON."""

    var text: String

    def __init__(out self, var text: String):
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def parse_document(text: String) raises JsonError -> JsonValue:
    """The JSON in `text`. A document that is not JSON is refused with komira's text (`JsonError: ... at line L, column
    C`), not serde_json's: the words of a parse error are not serde's. The members of an object keep their order and
    their duplicates."""
    try:
        return parse_json_value(text)
    except e:
        raise JsonError(String(e))


def write_text(value: JsonValue) -> String:
    """`value` as compact text, as `serde_json::to_string` writes it (members in the order they were put)."""
    return value.serialize()


# =============================================================================
# Reading.
# =============================================================================


def kind_words(value: JsonValue) -> String:
    """What `value` is, as serde says an unexpected value: `null`, ``boolean `true` ``, ``integer `5` ``,
    ``floating point `1.5` ``, `string "x"`, `sequence` or `map`."""
    if value.is_null():
        return String("null")
    if value.is_bool():
        try:
            if value.as_bool():
                return String("boolean `true`")
        except:
            pass
        return String("boolean `false`")
    if value.is_number():
        if value.is_integral_number():
            return String("integer `") + value.text + "`"
        return String("floating point `") + value.text + "`"
    if value.is_string():
        return String("string ") + debug_str(value.text)
    if value.is_array():
        return String("sequence")
    return String("map")


def invalid_type(value: JsonValue, expected: String) -> JsonError:
    """The refusal serde gives `value` where `expected` was wanted: `invalid type: <what it is>, expected <expected>`."""
    return JsonError(String("invalid type: ") + kind_words(value) + ", expected " + expected)


def expect_object(value: JsonValue, expected: String) raises JsonError:
    """Refuses `value` unless it is an object; `expected` names what was read (`struct Held`, `a map`)."""
    if not value.is_object():
        raise invalid_type(value, expected)


def struct_object(value: JsonValue, expected: String, fields: String, strict: Bool) raises JsonError -> JsonValue:
    """The object a struct's reader reads from `value`; `expected` names the struct (`struct Row`). An object is
    itself. An array is what serde's derived reader makes of a sequence: its elements are the struct's fields in their
    declared order (`fields`: their names separated by spaces, a name ending in `?` for a field with a default). A field
    past the last element is its default when it has one, and is otherwise refused (`invalid length <n>, expected
    <expected> with <m> elements`); an element past the last field is refused (`trailing characters` when `strict`,
    `invalid length <n>, expected fewer elements in array` when serde reads a `serde_json::Value`). Anything else is
    `invalid type`."""
    if value.is_object():
        return value.copy()
    if not value.is_array():
        raise invalid_type(value, expected)
    var names = fields.split(" ")
    var count = value.array_len()
    if count > len(names):
        if strict:
            raise JsonError("trailing characters")
        raise JsonError(String("invalid length ") + String(count) + ", expected fewer elements in array")
    var obj = JsonValue.empty_object()
    for i in range(len(names)):
        var name = String(names[i])
        var defaulted = name.endswith("?")
        if defaulted:
            var cut = String(name[byte = 0 : name.byte_length() - 1])
            name = cut^
        if i >= count:
            if defaulted:
                continue
            raise JsonError(
                String("invalid length ") + String(count) + ", expected " + expected + " with " + String(len(names))
                + " elements"
            )
        try:
            obj.set_member(name^, value.element_at(i))
        except e:  # Neither raises: `obj` is an object and `i` is below the array's length.
            raise JsonError(String(e))
    return obj^


def member(obj: JsonValue, key: String, strict: Bool) raises JsonError -> Optional[JsonValue]:
    """The member `key` of the object `obj`, none when it has none. A key named twice is refused when `strict` (serde
    reading the document: ``duplicate field `key` ``), and is its last value when not."""
    var found = Optional[JsonValue]()
    var count = 0
    for i in range(obj.num_members()):
        var name = String()
        try:
            name = obj.key_at(i)
        except:
            continue
        if name != key:
            continue
        count += 1
        if strict and count > 1:
            raise JsonError(String("duplicate field `") + key + "`")
        try:
            found = Optional[JsonValue](obj.value_at(i))
        except:
            pass
    return found^


def present(obj: JsonValue, key: String, strict: Bool) raises JsonError -> Optional[JsonValue]:
    """The member `key` of `obj` when it is there and not `null`: an `Option` field, which both leave none."""
    var found = member(obj, key, strict)
    if found and found.value().is_null():
        return Optional[JsonValue]()
    return found^


def required(obj: JsonValue, key: String, strict: Bool) raises JsonError -> JsonValue:
    """The member `key` of `obj`, or serde's ``missing field `key` `` when it has none."""
    var found = member(obj, key, strict)
    if not found:
        raise JsonError(String("missing field `") + key + "`")
    return found.take()


def field_names(names: String) -> List[String]:
    """The names in `names`, separated by spaces: the `allowed` of `deny_unknown` and `unknown_variant` as a line."""
    var out = List[String]()
    for name in names.split(" "):
        out.append(String(name))
    return out^


def _expected_names(allowed: List[String]) -> String:
    """The list serde gives of the fields a type knows: ```a` ``, ```a` or `b` ``, ``one of `a`, `b`, `c` ``."""
    if len(allowed) == 0:
        return String("there are no fields")
    if len(allowed) == 1:
        return String("`") + allowed[0] + "`"
    if len(allowed) == 2:
        return String("`") + allowed[0] + "` or `" + allowed[1] + "`"
    var out = String("one of ")
    for i in range(len(allowed)):
        if i > 0:
            out += ", "
        out += String("`") + allowed[i] + "`"
    return out^


def deny_unknown(obj: JsonValue, allowed: List[String]) raises JsonError:
    """Refuses a member of `obj` whose name is not in `allowed` (`#[serde(deny_unknown_fields)]`): ``unknown field `x`,
    expected one of `a`, `b` ``."""
    for i in range(obj.num_members()):
        var name = String()
        try:
            name = obj.key_at(i)
        except:
            continue
        var known = False
        for j in range(len(allowed)):
            if allowed[j] == name:
                known = True
                break
        if not known:
            raise JsonError(String("unknown field `") + name + "`, expected " + _expected_names(allowed))


def unknown_variant(found: String, names: List[String]) -> JsonError:
    """The refusal serde gives a string that names no variant of an enum: ``unknown variant `x`, expected `a` or `b` `` for
    two variants, ``expected one of `a`, `b`, `c` `` for more."""
    return JsonError(String("unknown variant `") + found + "`, expected " + _expected_names(names))


def variant_name(value: JsonValue) raises JsonError -> String:
    """The name of the unit variant `value` spells, as serde_json reads an enum: a string, or an object of one member,
    the name, whose value is `null` (`{"healthy":null}`). An object of another number of members is refused (`invalid
    value: map, expected map with a single key`), as is a member whose value is not `null` (`expected unit`); any other
    value is not a string."""
    if value.is_string():
        return value.text.copy()
    if not value.is_object():
        raise invalid_type(value, "a string")
    if value.num_members() != 1:
        raise JsonError("invalid value: map, expected map with a single key")
    var name = String()
    var unit = JsonValue.null()
    try:
        name = value.key_at(0)
        unit = value.value_at(0)
    except e:  # Neither raises: the object has one member.
        raise JsonError(String(e))
    if not unit.is_null():
        raise invalid_type(unit, "unit")
    return name^


def read_string(value: JsonValue) raises JsonError -> String:
    """`value` as a `String`: a JSON string."""
    if not value.is_string():
        raise invalid_type(value, "a string")
    return value.text.copy()


def read_bool(value: JsonValue) raises JsonError -> Bool:
    """`value` as a `bool`: `true` or `false`."""
    if not value.is_bool():
        raise invalid_type(value, "a boolean")
    try:
        return value.as_bool()
    except:
        raise invalid_type(value, "a boolean")


def _digits(value: JsonValue) -> Bool:
    """Whether `value` is a JSON number written as digits alone (no sign, fraction or exponent)."""
    if not value.is_number():
        return False
    var bytes = value.text.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        var byte = Int(bytes[i])
        if byte < 48 or byte > 57:
            return False
    return True


def read_u64(value: JsonValue) raises JsonError -> UInt64:
    """`value` as a `u64`: a JSON number of digits alone, at most `UInt64.MAX`. serde reads a negative integer as an
    `i64` (an invalid value of a `u64`) and a fraction, an exponent or a number past `u64` as a float (an invalid
    type)."""
    if value.is_number() and value.is_integral_number() and value.text.byte_length() > 0 and value.text.as_bytes()[0] == 45:
        raise JsonError(String("invalid value: integer `") + value.text + "`, expected u64")
    if not _digits(value):
        raise invalid_type(value, "u64")
    try:
        return value.as_uint64()
    except:
        raise JsonError(String("invalid type: floating point `") + value.text + "`, expected u64")


def read_u32(value: JsonValue) raises JsonError -> UInt32:
    """`value` as a `u32`: a `u64` (`read_u64`) of at most `UInt32.MAX`; the refusals say `u32`."""
    var wide: UInt64
    try:
        wide = read_u64(value)
    except e:
        raise JsonError(e.text.replace("expected u64", "expected u32"))
    if wide > UInt64(4294967295):
        raise JsonError(String("invalid value: integer `") + value.text + "`, expected u32")
    return UInt32(wide)


def read_array(value: JsonValue) raises JsonError -> List[JsonValue]:
    """The elements of `value`, an array (else serde's ``invalid type: ..., expected a sequence``)."""
    if not value.is_array():
        raise invalid_type(value, "a sequence")
    var out = List[JsonValue]()
    for i in range(value.array_len()):
        try:
            out.append(value.element_at(i))
        except e:  # Does not raise: `i` is below the array's length.
            raise JsonError(String(e))
    return out^


def read_string_list(value: JsonValue) raises JsonError -> List[String]:
    """`value` as a `Vec<String>`: an array of strings."""
    var elements = read_array(value)
    var out = List[String]()
    for i in range(len(elements)):
        out.append(read_string(elements[i]))
    return out^


# The typed readers of a field: `req_*` of a required field, `opt_*` of an `Option` field (absent and `null` are none),
# `*_or` of a field with `#[serde(default)]` (or a default function).


def req_string(obj: JsonValue, key: String, strict: Bool) raises JsonError -> String:
    """The required `String` field `key`."""
    return read_string(required(obj, key, strict))


def req_u64(obj: JsonValue, key: String, strict: Bool) raises JsonError -> UInt64:
    """The required `u64` field `key`."""
    return read_u64(required(obj, key, strict))


def req_u32(obj: JsonValue, key: String, strict: Bool) raises JsonError -> UInt32:
    """The required `u32` field `key`."""
    return read_u32(required(obj, key, strict))


def req_bool(obj: JsonValue, key: String, strict: Bool) raises JsonError -> Bool:
    """The required `bool` field `key`."""
    return read_bool(required(obj, key, strict))


def opt_string(obj: JsonValue, key: String, strict: Bool) raises JsonError -> Optional[String]:
    """The `Option<String>` field `key`."""
    var found = present(obj, key, strict)
    if not found:
        return Optional[String]()
    return Optional[String](read_string(found.value()))


def opt_u64(obj: JsonValue, key: String, strict: Bool) raises JsonError -> Optional[UInt64]:
    """The `Option<u64>` field `key`."""
    var found = present(obj, key, strict)
    if not found:
        return Optional[UInt64]()
    return Optional[UInt64](read_u64(found.value()))


def opt_u32(obj: JsonValue, key: String, strict: Bool) raises JsonError -> Optional[UInt32]:
    """The `Option<u32>` field `key`."""
    var found = present(obj, key, strict)
    if not found:
        return Optional[UInt32]()
    return Optional[UInt32](read_u32(found.value()))


def opt_bool(obj: JsonValue, key: String, strict: Bool) raises JsonError -> Optional[Bool]:
    """The `Option<bool>` field `key`."""
    var found = present(obj, key, strict)
    if not found:
        return Optional[Bool]()
    return Optional[Bool](read_bool(found.value()))


def string_or(obj: JsonValue, key: String, default: String, strict: Bool) raises JsonError -> String:
    """The `String` field `key`, `default` when it is absent (`null` is no `String`)."""
    var found = member(obj, key, strict)
    if not found:
        return default.copy()
    return read_string(found.value())


def u64_or(obj: JsonValue, key: String, default: UInt64, strict: Bool) raises JsonError -> UInt64:
    """The `u64` field `key`, `default` when it is absent."""
    var found = member(obj, key, strict)
    if not found:
        return default
    return read_u64(found.value())


def u32_or(obj: JsonValue, key: String, default: UInt32, strict: Bool) raises JsonError -> UInt32:
    """The `u32` field `key`, `default` when it is absent."""
    var found = member(obj, key, strict)
    if not found:
        return default
    return read_u32(found.value())


def bool_or(obj: JsonValue, key: String, default: Bool, strict: Bool) raises JsonError -> Bool:
    """The `bool` field `key`, `default` when it is absent."""
    var found = member(obj, key, strict)
    if not found:
        return default
    return read_bool(found.value())


# =============================================================================
# Writing.
# =============================================================================


def json_string(text: String) -> JsonValue:
    """A JSON string."""
    return JsonValue.from_string(text.copy())


def json_u64(n: UInt64) -> JsonValue:
    """A JSON number of the digits of `n`."""
    return JsonValue.from_u64(n)


def json_u32(n: UInt32) -> JsonValue:
    """A JSON number of the digits of `n`."""
    return JsonValue.from_u64(UInt64(n))


def json_bool(b: Bool) -> JsonValue:
    """`true` or `false`."""
    return JsonValue.from_bool(b)


def _push(mut array: JsonValue, var value: JsonValue):
    """Appends `value` to `array`, an array from `empty_array()` (komira refuses only a non-array)."""
    try:
        array.push(value^)
    except:
        pass


def _set(mut obj: JsonValue, var key: String, var value: JsonValue):
    """Appends the member `key` to `obj`, an object from `empty_object()` (komira refuses only a non-object)."""
    try:
        obj.set_member(key^, value^)
    except:
        pass


def json_strings(items: List[String]) -> JsonValue:
    """An array of strings (a `Vec<String>`)."""
    var out = JsonValue.empty_array()
    for i in range(len(items)):
        _push(out, json_string(items[i]))
    return out^


def json_array(var items: List[JsonValue]) -> JsonValue:
    """An array of `items`, in order."""
    var out = JsonValue.empty_array()
    for i in range(len(items)):
        _push(out, items[i].copy())
    return out^


struct ObjectWriter(Movable):
    """The members of one JSON object, as serde writes a struct (`ObjectWriter(False)`: in the order they are put) or a
    `BTreeMap` (`ObjectWriter(True)`: in the order of the bytes of the keys, a key put twice its last value). `build`
    makes the object."""

    var _by_key: Bool
    var _keys: List[String]
    var _values: List[JsonValue]

    def __init__(out self, by_key: Bool):
        self._by_key = by_key
        self._keys = List[String]()
        self._values = List[JsonValue]()

    def put(mut self, key: String, var value: JsonValue):
        """Puts the member `key`: at the end for a struct; at its place in the key order for a map, replacing the value
        of an equal key."""
        if not self._by_key:
            self._keys.append(key.copy())
            self._values.append(value^)
            return
        var low = 0
        var high = len(self._keys)
        while low < high:
            var middle = (low + high) // 2
            if key_less(self._keys[middle], key):
                low = middle + 1
            else:
                high = middle
        if low < len(self._keys) and self._keys[low] == key:
            self._values[low] = value^
            return
        self._keys.insert(low, key.copy())
        self._values.insert(low, value^)

    def put_string(mut self, key: String, text: String):
        """Puts the `String` member `key`."""
        self.put(key, json_string(text))

    def put_u64(mut self, key: String, n: UInt64):
        """Puts the `u64` member `key`."""
        self.put(key, json_u64(n))

    def put_u32(mut self, key: String, n: UInt32):
        """Puts the `u32` member `key`."""
        self.put(key, json_u32(n))

    def put_bool(mut self, key: String, b: Bool):
        """Puts the `bool` member `key`."""
        self.put(key, json_bool(b))

    def put_strings(mut self, key: String, items: List[String]):
        """Puts the `Vec<String>` member `key`."""
        self.put(key, json_strings(items))

    def put_some(mut self, key: String, var value: Optional[JsonValue]):
        """Puts the member `key` when `value` holds one, and writes nothing for none: an `Option` field under
        `#[serde(skip_serializing_if = "Option::is_none")]`."""
        if value:
            self.put(key, value.take())

    def put_nullable(mut self, key: String, var value: Optional[JsonValue]):
        """Puts the member `key`: the value, or `null` for none (an `Option` field with no `skip_serializing_if`)."""
        if value:
            self.put(key, value.take())
        else:
            self.put(key, JsonValue.null())

    def put_unless_empty(mut self, key: String, var value: JsonValue):
        """Puts the member `key` unless `value` is an empty array or an empty object: a `Vec` or a map under
        `#[serde(skip_serializing_if = "Vec::is_empty")]` (or `BTreeMap::is_empty`)."""
        if value.is_array() and value.array_len() == 0:
            return
        if value.is_object() and value.num_members() == 0:
            return
        self.put(key, value^)

    def build(var self) -> JsonValue:
        """The object, its members in the order described above."""
        var obj = JsonValue.empty_object()
        for i in range(len(self._keys)):
            _set(obj, self._keys[i].copy(), self._values[i].copy())
        return obj^
