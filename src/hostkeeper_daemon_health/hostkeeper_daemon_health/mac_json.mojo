# =============================================================================
# mac_json.mojo -- the few reads of a parsed JSON value the Mac's hardware readers share.
# =============================================================================
#
# Not a port of one Rust file: mac_panic.rs, mac_capacity.rs and mac_thermal.rs read their JSON with serde's derive and `Value`
# indexing; the same reads are written here once, over komira's `json`.
#
# Deviations from the Rust:
#   * A member named twice reads its last value, as serde's `Value` keeps it.
#   * serde's derive refuses a member of the wrong type (a number where it reads a string) and so the whole object; `text_member`
#     reports that through its `ok` flag.
# =============================================================================

from json import JsonValue


def present(value: JsonValue, key: String) -> Optional[JsonValue]:
    """The member `key` of `value`; none when `value` is no object or has none (null is a member that is there)."""
    var at = value.num_members()
    while at > 0:
        at -= 1
        try:
            if value.key_at(at) == key:
                return Optional[JsonValue](value.value_at(at))
        except:
            pass
    return Optional[JsonValue]()


def member(value: JsonValue, key: String) -> JsonValue:
    """The member `key` of `value`; null when `value` is no object or has none (serde's `Value` index)."""
    var found = present(value, key)
    if found:
        return found.take()
    return JsonValue.null()


def text_of(value: JsonValue) -> Optional[String]:
    """`value` as a string; none for any other value (`as_str`)."""
    try:
        return Optional[String](value.as_string())
    except:
        return Optional[String]()


def text_member(value: JsonValue, key: String, mut ok: Bool) -> Optional[String]:
    """The string member `key` of `value`: none when it is absent or null; `ok` is cleared when it is another kind of value (a
    derived `Option<String>` refuses it)."""
    var found = member(value, key)
    if found.is_null():
        return Optional[String]()
    var text = text_of(found)
    if not text:
        ok = False
    return text^


def elements(value: JsonValue) -> List[JsonValue]:
    """The elements of `value` when it is an array; none otherwise (`as_array`)."""
    var out = List[JsonValue]()
    try:
        for i in range(value.array_len()):
            out.append(value.element_at(i))
    except:
        pass
    return out^


def uint_of(value: JsonValue) -> Optional[UInt64]:
    """`value` as an unsigned integer; none for any other value, a negative number or a fraction included (`as_u64`)."""
    if not value.is_integral_number():
        return Optional[UInt64]()
    try:
        return Optional[UInt64](value.as_uint64())
    except:
        return Optional[UInt64]()


def uint_member(value: JsonValue, key: String, mut ok: Bool) -> Optional[UInt64]:
    """The unsigned integer member `key` of `value`: none when it is absent or null; `ok` is cleared when it is another kind of
    value (a derived `Option<u64>` refuses it)."""
    var found = member(value, key)
    if found.is_null():
        return Optional[UInt64]()
    var number = uint_of(found)
    if not number:
        ok = False
    return number


def list_member(value: JsonValue, key: String, mut ok: Bool) -> List[JsonValue]:
    """The array member `key` of `value`: empty when it is absent; `ok` is cleared when it is another kind of value, null
    included (a derived `Vec` refuses it)."""
    var found = present(value, key)
    if not found:
        return List[JsonValue]()
    if not found.value().is_array():
        ok = False
        return List[JsonValue]()
    return elements(found.value())


def reject_duplicates(value: JsonValue, names: List[String]) raises:
    """Raises when the object `value` names one of `names` more than once (serde's `duplicate field`)."""
    for i in range(len(names)):
        var seen = 0
        for j in range(value.num_members()):
            if value.key_at(j) == names[i]:
                seen += 1
        if seen > 1:
            raise Error("duplicate field " + names[i])
