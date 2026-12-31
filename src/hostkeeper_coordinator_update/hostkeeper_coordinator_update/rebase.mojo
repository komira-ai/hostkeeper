# =============================================================================
# rebase.mojo -- the create body of the new coordinator container.
# =============================================================================
#
# The port of crates/xtask/src/coordinator_update/rebase.rs: the old container,
# run on the new image. A pure function of the old container's inspect JSON,
# the old image's inspect JSON and the new image's id. The new container takes
# the old container's `Config` with its `Image` replaced, minus what the old
# image itself supplied, so the new image's own applies: a field of the
# container that equals the image's own value was never set by the operator.
# What the operator set (the command line, the environment, the labels, the
# mounts, the restart policy, the published ports, the network) stays exactly
# as it was. Rust's `serde_json::Map` sorts its keys; this port keeps the
# members in the order of the inspect, which Docker does not read.
# =============================================================================

from json import JsonValue


struct RebaseRefusal(Copyable, Movable, Writable):
    """Why no create body can be made: what the inspect JSON lacks. It writes
    its `text`."""

    var text: String
    """The refusal, `the container's inspect has no Config`."""

    def __init__(out self, var text: String):
        self.text = text^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


@fieldwise_init
struct _Member(Copyable, Movable):
    """One member of a JSON object."""

    var key: String
    var value: JsonValue


def _image_supplied() -> List[String]:
    """The `Config` fields whose value, when it equals the old image's own, the
    new image supplies."""
    var out = List[String]()
    out.append("Entrypoint")
    out.append("Cmd")
    out.append("User")
    out.append("WorkingDir")
    out.append("StopSignal")
    out.append("Healthcheck")
    out.append("ExposedPorts")
    out.append("Volumes")
    return out^


def _no_endpoints(mode: String) -> Bool:
    """The network modes that have no endpoint of their own to carry over."""
    return (
        mode == ""
        or mode == "host"
        or mode == "none"
        or mode == "default"
        or mode == "bridge"
    )


def _field(v: JsonValue, key: String) -> JsonValue:
    """`v[key]` of serde_json: null when `v` is no object or lacks `key`."""
    if v.has(key):
        try:
            return v.get(key)
        except:
            pass
    return JsonValue.null()


def _entries(v: JsonValue) -> List[_Member]:
    """The members of an object in order; none for any other value."""
    var out = List[_Member]()
    for i in range(v.num_members()):
        try:
            out.append(_Member(v.key_at(i), v.value_at(i)))
        except:
            pass
    return out^


def _elements(v: JsonValue) -> List[JsonValue]:
    """The elements of an array in order; none for any other value."""
    var out = List[JsonValue]()
    for i in range(v.array_len()):
        try:
            out.append(v.element_at(i))
        except:
            pass
    return out^


def _array_of(items: List[JsonValue]) -> JsonValue:
    """An array of copies of `items`."""
    var out = JsonValue.empty_array()
    for i in range(len(items)):
        try:
            out.push(items[i].copy())
        except:
            pass
    return out^


def _add(mut obj: JsonValue, key: String, value: JsonValue):
    """Appends the member `key`; `obj` is always an object here."""
    try:
        obj.set_member(key.copy(), value.copy())
    except:
        pass


def _put(obj: JsonValue, key: String, value: JsonValue) -> JsonValue:
    """`obj` with `key` set to `value`: replaced in place, else appended."""
    var out = JsonValue.empty_object()
    var replaced = False
    var members = _entries(obj)
    for i in range(len(members)):
        if members[i].key == key:
            if not replaced:
                _add(out, key, value)
                replaced = True
        else:
            _add(out, members[i].key, members[i].value)
    if not replaced:
        _add(out, key, value)
    return out^


def _drop(obj: JsonValue, key: String) -> JsonValue:
    """`obj` without the member `key`."""
    var out = JsonValue.empty_object()
    var members = _entries(obj)
    for i in range(len(members)):
        if members[i].key != key:
            _add(out, members[i].key, members[i].value)
    return out^


def _json_equal(a: JsonValue, b: JsonValue) -> Bool:
    """serde_json's `==`: the same kind and the same content; numbers by text,
    objects as maps whatever the order of their members."""
    if a.kind != b.kind:
        return False
    if a.is_null():
        return True
    if a.is_bool():
        return a.bool_val == b.bool_val
    if a.is_number() or a.is_string():
        return a.text == b.text
    if a.is_array():
        var xs = _elements(a)
        var ys = _elements(b)
        if len(xs) != len(ys):
            return False
        for i in range(len(xs)):
            if not _json_equal(xs[i], ys[i]):
                return False
        return True
    if a.num_members() != b.num_members():
        return False
    var members = _entries(a)
    for i in range(len(members)):
        if not b.has(members[i].key):
            return False
        if not _json_equal(members[i].value, _field(b, members[i].key)):
            return False
    return True


def _contains(items: List[JsonValue], needle: JsonValue) -> Bool:
    """Whether some element of `items` equals `needle`."""
    for i in range(len(items)):
        if _json_equal(items[i], needle):
            return True
    return False


def _set_or_remove(body: JsonValue, key: String, value: JsonValue) -> JsonValue:
    """Sets `key` to `value` unless it is an empty array or object, in which
    case the key goes."""
    var empty = (value.is_array() and value.array_len() == 0) or (
        value.is_object() and value.num_members() == 0
    )
    if empty:
        return _drop(body, key)
    return _put(body, key, value)


def _drop_own_env(body: JsonValue, own: JsonValue) -> JsonValue:
    """`Env` without the entries the old image supplies; the key goes when none
    are left."""
    var own_entries = _elements(own)
    var kept = List[JsonValue]()
    var entries = _elements(_field(body, "Env"))
    for i in range(len(entries)):
        if not _contains(own_entries, entries[i]):
            kept.append(entries[i].copy())
    return _set_or_remove(body, "Env", _array_of(kept))


def _drop_own_labels(body: JsonValue, own: JsonValue) -> JsonValue:
    """`Labels` without the labels the old image supplies; the key goes when
    none are left."""
    var kept = JsonValue.empty_object()
    var labels = _entries(_field(body, "Labels"))
    for i in range(len(labels)):
        var supplied = own.has(labels[i].key) and _json_equal(
            _field(own, labels[i].key), labels[i].value
        )
        if not supplied:
            _add(kept, labels[i].key, labels[i].value)
    return _set_or_remove(body, "Labels", kept)


def _anonymous_volumes(old: JsonValue) -> List[String]:
    """The volumes the container mounts that its `HostConfig` does not name:
    anonymous volumes the old image's `VOLUME` made. They are named as binds,
    so the new container mounts the same volume and its data, not a new empty
    one."""
    var host = _field(old, "HostConfig")
    var named = List[String]()
    var binds = _elements(_field(host, "Binds"))
    for i in range(len(binds)):
        if binds[i].is_string():
            var text = binds[i].text.copy()
            var parts = text.split(":")
            if len(parts) > 1:
                named.append(String(parts[1]))
    var host_mounts = _elements(_field(host, "Mounts"))
    for i in range(len(host_mounts)):
        var target = _field(host_mounts[i], "Target")
        if target.is_string():
            named.append(target.text.copy())
    var out = List[String]()
    var mounts = _elements(_field(old, "Mounts"))
    for i in range(len(mounts)):
        var kind = _field(mounts[i], "Type")
        if not (kind.is_string() and kind.text == "volume"):
            continue
        var name = _field(mounts[i], "Name")
        var to = _field(mounts[i], "Destination")
        if not (name.is_string() and to.is_string()):
            continue
        var rw = _field(mounts[i], "RW")
        var mode = String("")
        if rw.is_bool() and not rw.bool_val:
            mode = String(":ro")
        var is_named = False
        for j in range(len(named)):
            if named[j] == to.text:
                is_named = True
        if not is_named:
            out.append(name.text + ":" + to.text + mode)
    return out^


def _endpoints(old: JsonValue) -> JsonValue:
    """The endpoint of each network the container is on, with its aliases (but
    for the container's own short id, which Docker adds to every user network)
    and its fixed addresses."""
    var id_value = _field(old, "Id")
    var id = String("")
    if id_value.is_string():
        id = id_value.text.copy()
    var out = JsonValue.empty_object()
    var networks = _entries(_field(_field(old, "NetworkSettings"), "Networks"))
    for n in range(len(networks)):
        var settings = networks[n].value.copy()
        var endpoint = JsonValue.empty_object()
        var aliases = _field(settings, "Aliases")
        if aliases.is_array():
            var kept = List[JsonValue]()
            var names = _elements(aliases)
            for i in range(len(names)):
                if names[i].is_string() and not id.startswith(names[i].text):
                    kept.append(names[i].copy())
            _add(endpoint, "Aliases", _array_of(kept))
        var ipam = _field(settings, "IPAMConfig")
        if not ipam.is_null():
            _add(endpoint, "IPAMConfig", ipam)
        _add(out, networks[n].key, endpoint)
    return out^


def create_body(
    old: JsonValue, old_image: JsonValue, new_id: String
) raises RebaseRefusal -> JsonValue:
    """The body of `POST /containers/create` for the container `old` on the
    image `new_id`, where `old_image` is the image `old` runs. The error says
    what the inspect JSON lacks.

    Args:
        old: The inspect JSON of the old container.
        old_image: The inspect JSON of the image the old container runs.
        new_id: The id of the new image.

    Returns:
        The create body: the old `Config` less what the old image supplied,
        with `Image`, `HostConfig` and, on a user network, `NetworkingConfig`.
    """
    var config = _field(old, "Config")
    if not config.is_object():
        raise RebaseRefusal("the container's inspect has no Config")
    var body = _drop(_drop(config, "Hostname"), "Domainname")
    var own = _field(old_image, "Config")
    var supplied = _image_supplied()
    for i in range(len(supplied)):
        if _json_equal(_field(body, supplied[i]), _field(own, supplied[i])):
            body = _drop(body, supplied[i])
    body = _drop_own_env(body, _field(own, "Env"))
    body = _drop_own_labels(body, _field(own, "Labels"))
    body = _put(body, "Image", JsonValue.from_string(new_id.copy()))

    var host = _field(old, "HostConfig")
    if not host.is_object():
        host = JsonValue.empty_object()
    var anonymous = _anonymous_volumes(old)
    if len(anonymous) > 0:
        var binds = _elements(_field(host, "Binds"))
        for i in range(len(anonymous)):
            binds.append(JsonValue.from_string(anonymous[i].copy()))
        host = _put(host, "Binds", _array_of(binds))
    var mode_value = _field(host, "NetworkMode")
    var mode = String("")
    if mode_value.is_string():
        mode = mode_value.text.copy()
    body = _put(body, "HostConfig", host)
    if not _no_endpoints(mode) and not mode.startswith("container:"):
        var endpoints = _endpoints(old)
        if endpoints.num_members() > 0:
            var networking = JsonValue.empty_object()
            _add(networking, "EndpointsConfig", endpoints)
            body = _put(body, "NetworkingConfig", networking)
    return body^
