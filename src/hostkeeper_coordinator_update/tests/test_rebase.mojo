# =============================================================================
# test_rebase.mojo -- the old container's configuration on the new image.
# =============================================================================
#
# The port of crates/xtask/src/coordinator_update/tests_rebase.rs, with the
# fixtures `old_container` and `old_image` of tests.rs as JSON text. The bodies
# are compared as JSON values (objects whatever the order of their members),
# never as serialized text.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_coordinator_update.rebase import create_body

comptime NEW = "sha256:newimage"


def old_container() raises -> JsonValue:
    """The inspect of the running coordinator container of the tests."""
    return parse_json_value(
        """{
        "Id": "oldid0000000000",
        "Image": "sha256:oldimage",
        "Config": {
            "Hostname": "abc123",
            "Domainname": "",
            "User": "65532",
            "Image": "hostkeeper-coordinator:0.1.218",
            "Entrypoint": ["/hostkeeper-coordinator"],
            "Cmd": ["serve", "--listen", "192.0.2.5:8444", "--database-dsn-file", "/run/secrets/db-dsn"],
            "WorkingDir": "/",
            "Env": ["PATH=/usr/local/bin", "TZ=UTC", "SSL_CERT_FILE=/etc/ssl/ca.pem"],
            "Labels": {
                "org.opencontainers.image.version": "0.1.218",
                "com.docker.compose.service": "coordinator"
            }
        },
        "HostConfig": {
            "Binds": [
                "/srv/hostkeeper-coordinator/etc:/etc/hostkeeper-coordinator:ro",
                "hostkeeper-coordinator_hostkeeper-coordinator:/var/lib/hostkeeper-coordinator"
            ],
            "RestartPolicy": {"Name": "unless-stopped", "MaximumRetryCount": 0},
            "NetworkMode": "host"
        },
        "Mounts": [
            {"Type": "bind", "Source": "/srv/hostkeeper-coordinator/etc",
             "Destination": "/etc/hostkeeper-coordinator", "RW": false},
            {"Type": "volume", "Name": "hostkeeper-coordinator_hostkeeper-coordinator",
             "Destination": "/var/lib/hostkeeper-coordinator", "RW": true}
        ],
        "NetworkSettings": {"Networks": {"host": {}}}
    }"""
    )


def old_image() raises -> JsonValue:
    """The image the old container runs."""
    return parse_json_value(
        """{
        "Id": "sha256:oldimage",
        "RepoTags": ["hostkeeper-coordinator:0.1.218"],
        "Config": {
            "User": "65532",
            "Entrypoint": ["/hostkeeper-coordinator"],
            "Cmd": ["serve"],
            "WorkingDir": "/",
            "Env": ["PATH=/usr/local/bin", "SSL_CERT_FILE=/etc/ssl/ca.pem"],
            "Labels": {"org.opencontainers.image.version": "0.1.218"}
        }
    }"""
    )


def _json(text: String) raises -> JsonValue:
    return parse_json_value(text)


def _field(v: JsonValue, key: String) -> JsonValue:
    """`v[key]`, null when absent."""
    if v.has(key):
        try:
            return v.get(key)
        except:
            pass
    return JsonValue.null()


@fieldwise_init
struct _Member(Copyable, Movable):
    """One member of a JSON object."""

    var key: String
    var value: JsonValue


def _members(v: JsonValue) -> List[_Member]:
    var out = List[_Member]()
    for i in range(v.num_members()):
        try:
            out.append(_Member(v.key_at(i), v.value_at(i)))
        except:
            pass
    return out^


def _elements(v: JsonValue) -> List[JsonValue]:
    var out = List[JsonValue]()
    for i in range(v.array_len()):
        try:
            out.append(v.element_at(i))
        except:
            pass
    return out^


def _equal(a: JsonValue, b: JsonValue) -> Bool:
    """serde_json's `==`; objects as maps whatever the member order."""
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
            if not _equal(xs[i], ys[i]):
                return False
        return True
    if a.num_members() != b.num_members():
        return False
    var members = _members(a)
    for i in range(len(members)):
        if not b.has(members[i].key):
            return False
        if not _equal(members[i].value, _field(b, members[i].key)):
            return False
    return True


def _same(got: JsonValue, want: JsonValue) raises:
    assert_true(_equal(got, want), msg=got.serialize() + " != " + want.serialize())


def _put(obj: JsonValue, key: String, value: JsonValue) raises -> JsonValue:
    """`obj` with `key` set to `value` (replaced in place, else appended)."""
    var out = JsonValue.empty_object()
    var done = False
    var members = _members(obj)
    for i in range(len(members)):
        if members[i].key == key:
            out.set_member(key.copy(), value.copy())
            done = True
        else:
            out.set_member(members[i].key.copy(), members[i].value.copy())
    if not done:
        out.set_member(key.copy(), value.copy())
    return out^


def _without(obj: JsonValue, key: String) raises -> JsonValue:
    var out = JsonValue.empty_object()
    var members = _members(obj)
    for i in range(len(members)):
        if members[i].key != key:
            out.set_member(members[i].key.copy(), members[i].value.copy())
    return out^


def _set(v: JsonValue, path: List[String], value: JsonValue) raises -> JsonValue:
    """`v` with the member at `path` (objects only) set to `value`."""
    var rest = List[String]()
    for i in range(1, len(path)):
        rest.append(path[i].copy())
    if len(rest) == 0:
        return _put(v, path[0], value)
    return _put(v, path[0], _set(_field(v, path[0]), rest, value))


def _path(a: String, b: String = "") -> List[String]:
    """The path `a` (and `b` when given)."""
    var out = List[String]()
    out.append(a.copy())
    if b != "":
        out.append(b.copy())
    return out^


def _body(old: JsonValue, image: JsonValue) raises -> JsonValue:
    return create_body(old, image, String(NEW))


def _is_text(v: JsonValue, text: String) -> Bool:
    return v.is_string() and v.text == text


# Proves: the command line (Cmd) and every bind and volume are exactly the old
# container's, the restart policy is kept, the image is the new id, and the
# container's own hostname is not carried over. Catches: a rebase that rewrites
# the operator's command or mounts, or leaves the old image id or hostname in.
def test_the_command_line_mounts_and_restart_policy_are_the_old_containers_and_the_image_is_replaced() raises:
    var old = old_container()
    var body = _body(old, old_image())
    _same(_field(body, "Cmd"), _field(_field(old, "Config"), "Cmd"))
    _same(_field(body, "HostConfig"), _field(old, "HostConfig"))
    _same(
        _field(_field(body, "HostConfig"), "Binds"),
        _json(
            '["/srv/hostkeeper-coordinator/etc:/etc/hostkeeper-coordinator:ro",'
            ' "hostkeeper-coordinator_hostkeeper-coordinator:/var/lib/hostkeeper-coordinator"]'
        ),
    )
    _same(
        _field(_field(body, "HostConfig"), "RestartPolicy"),
        _json('{"Name": "unless-stopped", "MaximumRetryCount": 0}'),
    )
    assert_true(_is_text(_field(body, "Image"), NEW))
    assert_false(body.has("Hostname"))
    assert_false(body.has("Domainname"))
    assert_false(body.has("NetworkingConfig"))


# Proves: an entrypoint, user and working directory equal to the old image's
# are left to the new image; the environment and labels keep only what the
# container set; the command line the container set differently from the
# image stays; an image field equal to the container's (Cmd, Healthcheck,
# ExposedPorts) goes, one the image lacks (Volumes, StopSignal) stays.
# Catches: keeping an image-supplied field, or dropping an operator's.
def test_what_the_old_image_supplied_is_dropped_and_what_the_container_set_is_kept() raises:
    var body = _body(old_container(), old_image())
    for supplied in ["Entrypoint", "User", "WorkingDir"]:
        assert_false(body.has(String(supplied)), msg=String(supplied))
    _same(_field(body, "Env"), _json('["TZ=UTC"]'))
    _same(
        _field(body, "Labels"),
        _json('{"com.docker.compose.service": "coordinator"}'),
    )
    assert_equal(_field(body, "Cmd").array_len(), 5)

    var old = old_container()
    var image = old_image()
    old = _set(old, _path("Config", "Cmd"), _json('["serve"]'))
    old = _set(old, _path("Config", "Healthcheck"), _json('{"Test": ["CMD", "true"]}'))
    image = _set(image, _path("Config", "Healthcheck"), _json('{"Test": ["CMD", "true"]}'))
    old = _set(old, _path("Config", "StopSignal"), _json('"SIGTERM"'))
    old = _set(old, _path("Config", "ExposedPorts"), _json('{"8444/tcp": {}}'))
    image = _set(image, _path("Config", "ExposedPorts"), _json('{"8444/tcp": {}}'))
    old = _set(old, _path("Config", "Volumes"), _json('{"/data": {}}'))
    old = _set(old, _path("Config", "User"), _json('"1000"'))
    body = _body(old, image)
    for supplied in ["Cmd", "Healthcheck", "ExposedPorts", "Entrypoint", "WorkingDir"]:
        assert_false(body.has(String(supplied)), msg=String(supplied))
    assert_true(_is_text(_field(body, "StopSignal"), "SIGTERM"))
    _same(_field(body, "Volumes"), _json('{"/data": {}}'))
    assert_true(_is_text(_field(body, "User"), "1000"))


# Proves: an environment and labels that are all the image's leave no key, a
# label with another value stays, an image without a Config drops nothing, and
# a container whose Config has only an Image gets the new one and no Env.
# Catches: an empty Env or Labels left in the body, or a changed label dropped.
def test_an_environment_and_labels_all_the_images_leave_no_key_and_an_image_without_config_drops_nothing() raises:
    var old = old_container()
    old = _set(old, _path("Config", "Env"), _json('["PATH=/usr/local/bin"]'))
    old = _set(
        old,
        _path("Config", "Labels"),
        _json('{"org.opencontainers.image.version": "0.1.218"}'),
    )
    var body = _body(old, old_image())
    assert_false(body.has("Env"))
    assert_false(body.has("Labels"))

    old = _set(
        old,
        _path("Config", "Labels"),
        _json('{"org.opencontainers.image.version": "changed"}'),
    )
    body = _body(old, old_image())
    _same(
        _field(body, "Labels"),
        _json('{"org.opencontainers.image.version": "changed"}'),
    )

    body = _body(old_container(), _json("{}"))
    _same(
        _field(body, "Entrypoint"),
        _field(_field(old_container(), "Config"), "Entrypoint"),
    )
    _same(
        _field(body, "Env"),
        _field(_field(old_container(), "Config"), "Env"),
    )
    var bare = _set(old_container(), _path("Config"), _json('{"Image": "x"}'))
    body = _body(bare, old_image())
    assert_true(_is_text(_field(body, "Image"), NEW))
    assert_false(body.has("Env"))


# Proves: for a network mode of a user network, the endpoints are the
# container's networks with their aliases (without the container's own short
# id) and fixed addresses; the host's and the other built-in modes have none;
# neither has a container with no networks or no network mode. Catches: a
# user network's address or aliases lost, the short-id alias carried, or an
# endpoint written for a mode that has none.
def test_a_user_network_carries_its_aliases_and_fixed_addresses() raises:
    var old = old_container()
    old = _set(old, _path("HostConfig", "NetworkMode"), _json('"coordinator_default"'))
    old = _set(
        old,
        _path("NetworkSettings", "Networks"),
        _json(
            """{
        "coordinator_default": {
            "Aliases": ["coordinator", "oldid0000000"],
            "IPAMConfig": {"IPv4Address": "198.51.100.5"},
            "IPAddress": "198.51.100.5",
            "NetworkID": "abc"
        },
        "plain": {"IPAMConfig": null}
    }"""
        ),
    )
    var body = _body(old, old_image())
    _same(
        _field(body, "NetworkingConfig"),
        _json(
            """{"EndpointsConfig": {
            "coordinator_default": {"Aliases": ["coordinator"], "IPAMConfig": {"IPv4Address": "198.51.100.5"}},
            "plain": {}
        }}"""
        ),
    )
    assert_true(
        _is_text(_field(_field(body, "HostConfig"), "NetworkMode"), "coordinator_default")
    )

    for mode in ["host", "none", "default", "bridge", "", "container:abc"]:
        old = _set(
            old,
            _path("HostConfig", "NetworkMode"),
            JsonValue.from_string(String(mode)),
        )
        body = _body(old, old_image())
        assert_false(body.has("NetworkingConfig"), msg=String(mode))
    old = _set(old, _path("HostConfig", "NetworkMode"), _json('"coordinator_default"'))
    old = _set(old, _path("NetworkSettings", "Networks"), _json("{}"))
    body = _body(old, old_image())
    assert_false(body.has("NetworkingConfig"))
    old = _set(
        old,
        _path("HostConfig"),
        _without(_field(old, "HostConfig"), "NetworkMode"),
    )
    body = _body(old, old_image())
    assert_false(body.has("NetworkingConfig"))


# Proves: a volume the container mounts that no bind or mount of its
# HostConfig names (an anonymous volume of the old image's VOLUME) is added as
# a bind of the same volume (read-only when it is), so its data is not left
# behind; volumes the HostConfig names, nameless volumes and other mount types
# are not added; a null or missing HostConfig gets a Binds of its own. Catches:
# an anonymous volume's data left behind, or a named one bound twice.
def test_a_volume_the_old_image_made_is_mounted_again_by_name() raises:
    var old = old_container()
    var mounts = _field(old, "Mounts")
    mounts.push(_json('{"Type": "volume", "Name": "anon1", "Destination": "/data", "RW": true}'))
    mounts.push(_json('{"Type": "volume", "Name": "anon2", "Destination": "/cache", "RW": false}'))
    mounts.push(_json('{"Type": "volume", "Name": "viamounts", "Destination": "/m", "RW": true}'))
    mounts.push(_json('{"Type": "volume", "Destination": "/nameless", "RW": true}'))
    mounts.push(_json('{"Type": "tmpfs", "Destination": "/tmp"}'))
    old = _set(old, _path("Mounts"), mounts)
    old = _set(
        old,
        _path("HostConfig", "Mounts"),
        _json('[{"Type": "volume", "Source": "viamounts", "Target": "/m"}]'),
    )
    var body = _body(old, old_image())
    var binds = List[String]()
    var bound = _elements(_field(_field(body, "HostConfig"), "Binds"))
    for i in range(len(bound)):
        if bound[i].is_string():
            binds.append(bound[i].text.copy())
    var want = List[String]()
    want.append("/srv/hostkeeper-coordinator/etc:/etc/hostkeeper-coordinator:ro")
    want.append("hostkeeper-coordinator_hostkeeper-coordinator:/var/lib/hostkeeper-coordinator")
    want.append("anon1:/data")
    want.append("anon2:/cache:ro")
    assert_equal(len(binds), len(want))
    for i in range(len(want)):
        assert_equal(binds[i], want[i])
    _same(
        _field(_field(body, "HostConfig"), "Mounts"),
        _field(_field(old, "HostConfig"), "Mounts"),
    )

    old = old_container()
    old = _set(old, _path("HostConfig"), _json('{"Binds": null}'))
    old = _set(
        old,
        _path("Mounts"),
        _json('[{"Type": "volume", "Name": "anon1", "Destination": "/data", "RW": true}]'),
    )
    body = _body(old, old_image())
    _same(_field(body, "HostConfig"), _json('{"Binds": ["anon1:/data"]}'))
    old = _without(old, "HostConfig")
    body = _body(old, old_image())
    _same(_field(body, "HostConfig"), _json('{"Binds": ["anon1:/data"]}'))


# Proves: an inspect with no Config is refused with the exact text. Catches: a
# body made from an inspect that lacks the container's configuration.
def test_an_inspect_without_a_config_is_refused() raises:
    var inspect = _json('{"Id": "x"}')
    var image = old_image()
    var caught = Optional[String]()
    try:
        _ = create_body(inspect, image, String(NEW))
    except e:
        caught = String(e)
    assert_true(Bool(caught), msg="no refusal")
    assert_equal(caught.value(), "the container's inspect has no Config")


# Proves: an image field that differs from the container's in an array element, in an object's member count, in an object's keys, or in a member's value is kept, and one that is equal down to a boolean is dropped.
# Catches: a comparison that calls different arrays or objects equal, or equal ones different.
def test_an_image_field_is_dropped_only_when_it_equals_the_containers_down_to_the_leaves() raises:
    var cases: List[List[String]] = [
        ['["serve","a"]', '["serve","b"]'],
        ['{"Interval":1}', '{"Interval":1,"Retries":2}'],
        ['{"8444/tcp":{}}', '{"9000/tcp":{}}'],
        ['{"Interval":1}', '{"Interval":2}'],
    ]
    var names: List[String] = ["Cmd", "Healthcheck", "ExposedPorts", "Healthcheck"]
    for i in range(len(cases)):
        var old = _set(old_container(), _path("Config", names[i]), _json(cases[i][0]))
        var image = _set(old_image(), _path("Config", names[i]), _json(cases[i][1]))
        var body = _body(old, image)
        _same(_field(body, names[i]), _json(cases[i][0]))

    var flagged = '{"Test":["CMD","true"],"Disabled":true}'
    var old = _set(old_container(), _path("Config", "Healthcheck"), _json(flagged))
    var image = _set(old_image(), _path("Config", "Healthcheck"), _json(flagged))
    assert_false(_body(old, image).has("Healthcheck"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
