# =============================================================================
# state_json.mojo -- the small JSON helpers the row modules of the desired state and its parts share.
# =============================================================================
#
# The port of `json_of` and `key_text` of crates/hostkeeper-coordinator/src/store/postgres/state.rs (and the private
# copy of `key_text` of groups.rs), with what the row modules need of `serde_json::Value` as a map:
#
# - `json_of`: a value as the JSON its file holds (text as a string, JSON as itself, none for anything else).
# - `key_text`: the text of column `i` of a key, empty for a key that is not text.
# - `Nested`: a `BTreeMap<String, BTreeMap<String, Value>>` the loads build the files' JSON in (the entry of an outer key
#   made when it is first named, a later value of an inner key replacing an earlier one), built as an object of objects
#   in key order.
# - `member_names`, `member_of` and `array_of`: the members of an object as a `serde_json::Map` holds them (distinct names
#   in key order, a name written twice its last value), and the elements of an array.
# - `json_array_of`: an array from a list.
#
# Not in the Rust: komira's `key_at`, `value_at` and `element_at` raise for an index out of range; each is wrapped once
# in a helper that answers null for an index no caller passes, so the callers do not carry an `except` that cannot run.
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import ObjectWriter
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet
from hostkeeper_coordinator_store.rows import KeyVal, Val


def json_of(value: Val) -> Optional[JsonValue]:
    """A value as the JSON its file holds: text as a string, JSON as itself; none for `NULL` (which the file leaves
    out) and for a value of any other kind."""
    if value.kind == Val.TEXT:
        return Optional[JsonValue](JsonValue.from_string(value.text_value.copy()))
    if value.kind == Val.JSON:
        return Optional[JsonValue](value.json_value.copy())
    return Optional[JsonValue]()


def json_or_null(value: Optional[JsonValue]) -> JsonValue:
    """The JSON `value` holds, `null` for none (`unwrap_or_default` of a `serde_json::Value`)."""
    if value:
        return value.value().copy()
    return JsonValue.null()


def key_text(key: List[KeyVal], i: Int) -> String:
    """The text of column `i` of a key: empty for a key that is not text, which no table of a part read as JSON has."""
    if i < len(key):
        var found = key[i].as_text()
        if found:
            return found.take()
    return String()


def key_at(value: JsonValue, i: Int) -> String:
    """The name of the `i`-th member of the object `value`, `i` below its member count."""
    try:
        return value.key_at(i)
    except:
        return String()  # cov: unreachable komira raises only for an index out of range, and every caller passes one below the count


def value_at(value: JsonValue, i: Int) -> JsonValue:
    """The value of the `i`-th member of the object `value`, `i` below its member count."""
    try:
        return value.value_at(i)
    except:
        return JsonValue.null()  # cov: unreachable komira raises only for an index out of range, and every caller passes one below the count


def element_at(value: JsonValue, i: Int) -> JsonValue:
    """The `i`-th element of the array `value`, `i` below its length."""
    try:
        return value.element_at(i)
    except:
        return JsonValue.null()  # cov: unreachable komira raises only for an index out of range, and every caller passes one below the count


def push(mut array: JsonValue, var value: JsonValue):
    """Appends `value` to `array`, an array from `JsonValue.empty_array()`."""
    try:
        array.push(value^)
    except:
        pass  # cov: unreachable komira refuses only a value that is no array, and every caller passes an array


def member_names(obj: JsonValue) -> List[String]:
    """The distinct member names of the object `obj` in key order, as a `serde_json::Map` hands them out; none for a
    value that is no object."""
    var names = OrderedSet()
    if obj.is_object():
        for i in range(obj.num_members()):
            _ = names.insert(key_at(obj, i))
    return names.keys()


def member_of(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """The member `key` of `obj`, the last one when it is written twice (as a `serde_json::Value` map keeps it); none
    when `obj` is no object or has none."""
    var found = Optional[JsonValue]()
    if obj.is_object():
        for i in range(obj.num_members()):
            if key_at(obj, i) == key:
                found = Optional[JsonValue](value_at(obj, i))
    return found^


def array_of(value: Optional[JsonValue]) -> List[JsonValue]:
    """The elements of the array `value` holds; none for no value or a value that is no array (`into_iter().flatten()`
    of an `Option<&Vec<Value>>`)."""
    var out = List[JsonValue]()
    if value and value.value().is_array():
        for i in range(value.value().array_len()):
            out.append(element_at(value.value(), i))
    return out^


def json_array_of(var items: List[JsonValue]) -> JsonValue:
    """An array of `items`, in order."""
    var out = JsonValue.empty_array()
    for i in range(len(items)):
        push(out, items[i].copy())
    return out^


struct _Slot(Copyable, Movable):
    """The members of one outer key, in the order they were put."""

    var names: List[String]
    var values: List[JsonValue]

    def __init__(out self):
        self.names = List[String]()
        self.values = List[JsonValue]()


struct Nested(Copyable, Movable):
    """A `BTreeMap<String, BTreeMap<String, Value>>` under construction: `touch` makes the entry of an outer key (the
    `entry(key).or_default()` of Rust), `put` sets an inner key under it (a later value of one key replaces an earlier),
    `build` writes the object of objects, both levels in key order."""

    var _index: OrderedMap[Int]
    var _slots: List[_Slot]

    def __init__(out self):
        self._index = OrderedMap[Int]()
        self._slots = List[_Slot]()

    def touch(mut self, outer: String) -> Int:
        """The place of the entry of `outer`, made when it is not there."""
        var found = self._index.get(outer)
        if found:
            return found.value()
        var at = len(self._slots)
        self._slots.append(_Slot())
        _ = self._index.insert(outer, at)
        return at

    def contains(self, outer: String) -> Bool:
        """Whether the entry of `outer` was made."""
        return self._index.contains(outer)

    def put(mut self, outer: String, inner: String, var value: JsonValue):
        """Sets the member `inner` of the entry of `outer`, made when it is not there."""
        var at = self.touch(outer)
        self._slots[at].names.append(inner.copy())
        self._slots[at].values.append(value^)

    def build(self) -> JsonValue:
        """The object whose members are the outer keys and whose values are the objects of their inner members."""
        var outer = ObjectWriter(True)
        for i in range(len(self._index)):
            var slot = self._slots[self._index.value_at(i)].copy()
            var inner = ObjectWriter(True)
            for j in range(len(slot.names)):
                inner.put(slot.names[j], slot.values[j].copy())
            outer.put(self._index.key_at(i), inner^.build())
        return outer^.build()
