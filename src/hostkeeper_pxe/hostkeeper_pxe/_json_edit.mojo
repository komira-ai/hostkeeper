# =============================================================================
# _json_edit.mojo -- the edits of a `JsonValue` object that komira's `json` does not make: komira's `set_member` appends and
# raises, and it has no way to replace or remove a member. The seal (seal.mojo) builds its object with `put`; the tests of
# the fetch and the release builder (`testing_release`) change a parsed `netboot.json` with `replace` and `remove`.
# =============================================================================

from json import JSON_OBJECT, JsonValue


def new_object() -> JsonValue:
    """An empty JSON object."""
    return JsonValue.empty_object()


def put(mut obj: JsonValue, key: String, var value: JsonValue):
    """Appends the member `key` to the object `obj`; nothing else is checked (a key is added once by its caller)."""
    obj.obj_keys.append(key.copy())
    obj.children.append(value^)


def index_of(obj: JsonValue, key: String) -> Int:
    """The place of the first member `key` of `obj`, -1 when it has none."""
    for i in range(len(obj.obj_keys)):
        if obj.obj_keys[i] == key:
            return i
    return -1


def replace(mut obj: JsonValue, key: String, var value: JsonValue):
    """Sets the member `key` of `obj` to `value`: in its place when it has one, at the end when it has not."""
    var at = index_of(obj, key)
    if at < 0:
        put(obj, key, value^)
    else:
        obj.children[at] = value^


def remove(mut obj: JsonValue, key: String) -> Bool:
    """Removes the member `key` of `obj`; whether it had one."""
    var at = index_of(obj, key)
    if at < 0:
        return False
    _ = obj.obj_keys.pop(at)
    _ = obj.children.pop(at)
    return True


def member(obj: JsonValue, key: String) -> Optional[JsonValue]:
    """A copy of the member `key` of `obj`, none when it has none."""
    var at = index_of(obj, key)
    if at < 0:
        return None
    return Optional[JsonValue](obj.children[at].copy())
