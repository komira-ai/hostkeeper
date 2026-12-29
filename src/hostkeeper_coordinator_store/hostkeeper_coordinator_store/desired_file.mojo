# =============================================================================
# desired_file.mojo -- the desired-state file's text: the single state of earlier builds, or the map of services.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/desired_file.rs: `parse_file` (a map file, or the single state of
# earlier builds as the legacy service's; a key the state does not have is refused, so an earlier build refuses what it
# cannot read rather than lose it), `parse_entry` (one service's state, read strictly, and its `digests`) and `encode`
# (the text of the file holding a `Held`, pretty-printed as `serde_json::to_vec_pretty` does, one newline at the end).
# The Postgres store cuts its rows from this text and rebuilds it to read them back.
#
# The Rust functions take and give bytes; these take and give a `String` (a `String` is always UTF-8; a file or column
# that is not UTF-8 is refused where the bytes become a `String`).
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import (
    ObjectWriter,
    invalid_type,
    parse_document,
    write_text,
)
from hostkeeper_coordinator_store.desired import Desired, Held
from hostkeeper_coordinator_store.errors import DesiredError
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.ordered import OrderedSet
from hostkeeper_coordinator_store.registry import Registry


def _key_at(value: JsonValue, i: Int) -> String:
    """The name of the `i`-th member of the object `value`, `i` below its member count."""
    try:
        return value.key_at(i)
    except:
        return String()


def _value_at(value: JsonValue, i: Int) -> JsonValue:
    """The value of the `i`-th member of the object `value`, `i` below its member count."""
    try:
        return value.value_at(i)
    except:
        return JsonValue.null()


def _element_at(value: JsonValue, i: Int) -> JsonValue:
    """The `i`-th element of the array `value`, `i` below its length."""
    try:
        return value.element_at(i)
    except:
        return JsonValue.null()


def _last(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """The member `key` of `obj`, the last one when it is written twice (as a `serde_json::Value` map keeps it); none
    when `obj` is no object or has none."""
    var found = Optional[JsonValue]()
    if not obj.is_object():
        return found^
    for i in range(obj.num_members()):
        if _key_at(obj, i) == key:
            found = Optional[JsonValue](_value_at(obj, i))
    return found^


def _sorted_keys(obj: JsonValue) -> List[String]:
    """The distinct member names of `obj` in key order, as a `serde_json::Map` (a `BTreeMap`) hands them out."""
    var keys = OrderedSet()
    for i in range(obj.num_members()):
        _ = keys.insert(_key_at(obj, i))
    return keys.keys()


def _without(obj: JsonValue, key: String) -> JsonValue:
    """The members of `obj` except those named `key`, in their order."""
    var writer = ObjectWriter(False)
    for i in range(obj.num_members()):
        var name = _key_at(obj, i)
        if name != key:
            writer.put(name, _value_at(obj, i))
    return writer^.build()


struct EntryIn(Copyable, Movable):
    """What one service's entry in the file holds: its desired state and its registry."""

    var desired: Desired
    var digests: Registry

    def __init__(out self, var desired: Desired, var digests: Registry):
        self.desired = desired^
        self.digests = digests^


def parse_entry(value: JsonValue) raises DesiredError -> EntryIn:
    """The desired state and the registry of one service's entry in the file: the state's own keys, read strictly (an
    unknown key is refused, the state is checked), and `digests` (the registry, read first)."""
    if not value.is_object():
        raise DesiredError.malformed(invalid_type(value, "a map").text)
    var digests = Registry()
    var found = _last(value, "digests")
    if found:
        try:
            digests = Registry.read(found.value())
        except e:
            raise DesiredError.of_registry(e)
    var desired: Desired
    try:
        desired = Desired.from_json(_without(value, "digests"), False)
    except e:
        raise DesiredError.malformed(e.text)
    desired.checked()
    return EntryIn(desired^, digests^)


def parse_file(text: String, legacy: Optional[String]) raises DesiredError -> Held:
    """The services in `text`: a map file, or the single state of earlier builds as the legacy service's (`legacy`; with
    none set that file is refused as `NoLegacyService`). A map file refuses any top-level key but `services` and
    `host_groups` (the first, in key order, named), and reads its host groups checked."""
    var value: JsonValue
    try:
        value = parse_document(text)
    except e:
        raise DesiredError.malformed(e.text)
    var held = Held()
    var services = _last(value, "services")
    if not services:
        if not legacy:
            raise DesiredError.no_legacy_service()
        var entry = parse_entry(value)
        held.insert(legacy.value(), entry.desired.copy(), entry.digests.copy())
        return held^
    var keys = _sorted_keys(value)
    for i in range(len(keys)):
        if keys[i] != "services" and keys[i] != "host_groups":
            raise DesiredError.malformed(String("unknown field `") + keys[i] + "`")
    var groups = _last(value, "host_groups")
    if groups:
        try:
            held.host_groups = HostGroups.read(groups.value())
        except e:
            raise DesiredError.malformed(e.text)
    var map = services.take()
    if not map.is_object():
        raise DesiredError.malformed(invalid_type(map, "a map").text)
    var names = _sorted_keys(map)
    for i in range(len(names)):
        var found = _last(map, names[i])
        var entry = parse_entry(found.take())
        held.insert(names[i], entry.desired.copy(), entry.digests.copy())
    return held^


def _indent(depth: Int) -> String:
    var out = String()
    for _ in range(depth):
        out += "  "
    return out^


def _pretty(value: JsonValue, depth: Int, mut out: String):
    """Appends `value` as `serde_json::to_string_pretty` writes it: two spaces a level, `"key": value`, an empty array
    or object as `[]` or `{}`."""
    if value.is_object() and value.num_members() > 0:
        out += "{\n"
        var count = value.num_members()
        for i in range(count):
            out += _indent(depth + 1)
            out += write_text(JsonValue.from_string(_key_at(value, i)))
            out += ": "
            _pretty(_value_at(value, i), depth + 1, out)
            out += ",\n" if i + 1 < count else "\n"
        out += _indent(depth) + "}"
    elif value.is_array() and value.array_len() > 0:
        out += "[\n"
        var count = value.array_len()
        for i in range(count):
            out += _indent(depth + 1)
            _pretty(_element_at(value, i), depth + 1, out)
            out += ",\n" if i + 1 < count else "\n"
        out += _indent(depth) + "]"
    else:
        out += write_text(value)


def write_pretty(value: JsonValue) -> String:
    """`value` as `serde_json::to_string_pretty` writes it (no newline at the end)."""
    var out = String()
    _pretty(value, 0, out)
    return out^


def encode(held: Held, legacy: Optional[String]) -> String:
    """The text of the file holding `held`: the single state of earlier builds while `legacy` is the only service and
    no host group is held (which earlier builds read, and whose reader refuses the map form); the map otherwise
    (`services`, and `host_groups` only while a group is held). Pretty-printed, one newline at the end."""
    var single = (
        len(held.desired) == 1
        and Bool(legacy)
        and held.desired.key_at(0) == legacy.value()
        and held.host_groups.is_empty()
    )
    var document: JsonValue
    if single:
        document = held.entry_json(held.desired.key_at(0), held.desired.value_at(0))
    else:
        var services = ObjectWriter(True)
        for i in range(len(held.desired)):
            var name = held.desired.key_at(i)
            services.put(name, held.entry_json(name, held.desired.value_at(i)))
        var file = ObjectWriter(False)
        file.put("services", services^.build())
        if not held.host_groups.is_empty():
            file.put("host_groups", held.host_groups.to_json())
        document = file^.build()
    return write_pretty(document) + "\n"
