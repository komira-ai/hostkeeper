# =============================================================================
# _json_read.mojo -- reading the wire's JSON as serde reads the Rust types.
# =============================================================================
#
# The Rust crate reads its JSON with serde's derived readers. These helpers are
# the rules those readers apply, so that each type of this package reads a
# document as the Rust type does:
#
#   - A struct reads an object. Its members are found by name; a member it does
#     not know is skipped, unless the type denies unknown fields
#     (`deny_unknown`). A field named twice is refused (`duplicate field`),
#     but only where serde reads the document itself: under a field read
#     leniently (`lenient` in the Rust crate), serde first reads the value as a
#     `serde_json::Value`, which keeps the last of two members of one name, so
#     there a field named twice is its last value. `member` takes that choice
#     as `strict`, and every reader passes it down to what it reads.
#   - A struct reads an array too, as serde's derived readers read a sequence
#     (`struct_object`): its elements are the fields in their declared order.
#   - An enum of unit variants reads a string, or an object of one member, the
#     variant's name, whose value is `null` (`variant_name`).
#   - A map (`BTreeMap`) keeps the last value of a key named twice, wherever it
#     is read.
#   - An `Option` field that is absent or `null` is none; a field that is not
#     an `Option` and has no default is required (`missing field`), and `null`
#     is no value of it.
#   - A `u64` or a `u32` is a JSON number written as digits alone: no sign, no
#     fraction, no exponent (serde_json reads `1.0`, `1e3` and `-0` as floats),
#     and no more than the type holds.
#
# A refusal is a `WireError`. Its text is modelled on serde's
# (`invalid type: string "x", expected u64`, `missing field \`version\``)
# without the line and column serde_json appends; the texts the Rust crate
# writes itself are each type's own, word for word.
# =============================================================================

from json import JsonValue

from hostkeeper_wire._debug import debug_str


struct WireError(Copyable, Equatable, Movable, Writable):
    """Why JSON is not the wire value it was read as. The text names what was wrong: serde's words for a document of
    the wrong shape, and the Rust crate's own text for a value that breaks a rule of this package.
    """

    var text: String

    def __init__(out self, var text: String):
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def kind_words(value: JsonValue) -> String:
    """What `value` is, as serde says an unexpected value: `null`, ``boolean `true` ``, ``integer `5` ``,
    ``floating point `1.5` ``, `string "x"`, `sequence` or `map`.
    """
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


def invalid_type(value: JsonValue, expected: String) -> WireError:
    """serde's refusal of `value` where `expected` was wanted: `invalid type: <what it is>, expected <expected>`."""
    return WireError(String("invalid type: ") + kind_words(value) + ", expected " + expected)


def expect_object(value: JsonValue, expected: String) raises WireError:
    """Refuses `value` unless it is an object; `expected` names what was read (`struct Heartbeat`, `a map`)."""
    if not value.is_object():
        raise invalid_type(value, expected)


def struct_object(value: JsonValue, expected: String, fields: String, strict: Bool) raises WireError -> JsonValue:
    """The object a struct's reader reads from `value`; `expected` names the struct (`struct StepRun`). An object is
    itself. An array is what serde's derived reader makes of a sequence: its elements are the struct's fields in their
    declared order (`fields`: their names separated by spaces, a name ending in `?` for a field with a default). A field
    past the last element is its default when it has one, and is otherwise refused (`invalid length <n>, expected
    <expected> with <m> elements`); an element past the last field is refused (`trailing characters` when serde reads
    the document, when `strict`, and `invalid length <n>, expected fewer elements in array` when it reads a
    `serde_json::Value`). Anything else is `invalid type`.
    """
    if value.is_object():
        return value.copy()
    if not value.is_array():
        raise invalid_type(value, expected)
    var names = fields.split(" ")
    var count = value.array_len()
    if count > len(names):
        if strict:
            raise WireError("trailing characters")
        raise WireError(String("invalid length ") + String(count) + ", expected fewer elements in array")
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
            raise WireError(
                String("invalid length ") + String(count) + ", expected " + expected + " with " + String(len(names))
                + " elements"
            )
        try:
            obj.set_member(name^, value.element_at(i))
        except e:  # Neither raises: `obj` is an object and `i` is below the array's length.
            raise WireError(String(e))
    return obj^


def member(obj: JsonValue, key: String, strict: Bool) raises WireError -> Optional[JsonValue]:
    """The member `key` of the object `obj`, none when it has none. A key named twice is refused when `strict` (serde
    reading the document: `duplicate field`), and is its last value when not (serde reading a `serde_json::Value`).
    """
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
            raise WireError(String("duplicate field `") + key + "`")
        try:
            found = Optional[JsonValue](obj.value_at(i))
        except:
            pass
    return found^


def present(obj: JsonValue, key: String, strict: Bool) raises WireError -> Optional[JsonValue]:
    """The member `key` of `obj` when it is there and not `null`: an `Option` field, which both leave none."""
    var found = member(obj, key, strict)
    if found and found.value().is_null():
        return Optional[JsonValue]()
    return found^


def required(obj: JsonValue, key: String, strict: Bool) raises WireError -> JsonValue:
    """The member `key` of `obj`, or serde's ``missing field `key` `` when it has none."""
    var found = member(obj, key, strict)
    if not found:
        raise WireError(String("missing field `") + key + "`")
    return found.take()


def _expected_names(allowed: List[String]) -> String:
    """serde's list of the fields a type knows: ```a` ``, ```a` or `b` ``, ``one of `a`, `b`, `c` ``."""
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


def deny_unknown(obj: JsonValue, allowed: List[String]) raises WireError:
    """Refuses a member of `obj` whose name is not in `allowed` (`#[serde(deny_unknown_fields)]`)."""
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
            raise WireError(String("unknown field `") + name + "`, expected " + _expected_names(allowed))


def unknown_variant(found: String, names: List[String]) -> WireError:
    """serde's refusal of a string that names no variant of an enum: ``unknown variant `x`, expected `a` or `b` `` for
    two variants, ``expected one of `a`, `b`, `c` `` for more."""
    return WireError(String("unknown variant `") + found + "`, expected " + _expected_names(names))


def variant_name(value: JsonValue) raises WireError -> String:
    """The name of the unit variant `value` spells, as serde_json reads an enum: a string, or an object of one member,
    the name, whose value is `null` (`{"healthy":null}`). An object of another number of members is refused (`invalid
    value: map, expected map with a single key`), as is a member whose value is not `null` (`expected unit`); any other
    value is not a string."""
    if value.is_string():
        return value.text.copy()
    if not value.is_object():
        raise invalid_type(value, "a string")
    if value.num_members() != 1:
        raise WireError("invalid value: map, expected map with a single key")
    var name = String()
    var unit = JsonValue.null()
    try:
        name = value.key_at(0)
        unit = value.value_at(0)
    except e:  # Neither raises: the object has one member.
        raise WireError(String(e))
    if not unit.is_null():
        raise invalid_type(unit, "unit")
    return name^


def read_string(value: JsonValue) raises WireError -> String:
    """`value` as a `String`: a JSON string."""
    if not value.is_string():
        raise invalid_type(value, "a string")
    return value.text.copy()


def read_bool(value: JsonValue) raises WireError -> Bool:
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


def read_u64(value: JsonValue) raises WireError -> UInt64:
    """`value` as a `u64`: a JSON number of digits alone, at most `UInt64.MAX`. serde reads a negative integer as an
    `i64` (an invalid value of a `u64`) and a fraction, an exponent or a number past `u64` as a float (an invalid
    type).
    """
    if value.is_number() and value.is_integral_number() and value.text.byte_length() > 0 and value.text.as_bytes()[0] == 45:
        raise WireError(String("invalid value: integer `") + value.text + "`, expected u64")
    if not _digits(value):
        raise invalid_type(value, "u64")
    try:
        return value.as_uint64()
    except:
        raise WireError(String("invalid type: floating point `") + value.text + "`, expected u64")


def read_u32(value: JsonValue) raises WireError -> UInt32:
    """`value` as a `u32`: a `u64` (`read_u64`) of at most `UInt32.MAX`."""
    var wide: UInt64
    try:
        wide = read_u64(value)
    except e:
        raise WireError(e.text.replace("expected u64", "expected u32"))
    if wide > UInt64(4294967295):
        raise WireError(String("invalid value: integer `") + value.text + "`, expected u32")
    return UInt32(wide)
