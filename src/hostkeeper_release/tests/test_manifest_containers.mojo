# =============================================================================
# test_manifest_containers.mojo -- a manifest's containers: their units, ports
# and volumes.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/manifest/containers.rs. A nested
# grammar error (a unit or a path rule) is part of the refusal's text.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.release import Container, Manifest, Port, Volume
from hostkeeper_release import ManifestError, check_manifest
from hostkeeper_testkit import LINUX, container, container_manifest, web

comptime NOT_THE_SERVICES = "does not begin with the service name, alone or followed by `-`"
comptime NOT_A_UNIT = "is not a unit of a kind a package may carry (`.service`, `.socket`, `.timer`)"
comptime BAD_INSTANCE = "has an instance outside `A-Za-z0-9_.-`, 1 to 64 bytes"
comptime DOT_COMPONENT = "has a `.` or `..` component"
comptime NOT_ABSOLUTE = "is not absolute"


def _q(value: String) -> String:
    return String('"') + value + '"'


def _with(containers: List[Container], run: List[String]) -> Manifest:
    var m = container_manifest()
    m.containers = containers.copy()
    m.run = run.copy()
    return m^


def _one(unit: String) -> List[String]:
    return List[String](unit)


def _single(c: Container) -> List[Container]:
    var out = List[Container]()
    out.append(c.copy())
    return out^


def _refusal(m: Manifest) raises -> ManifestError:
    """The error `m` is refused with; raises when it is taken."""
    var caught = Optional[ManifestError]()
    try:
        check_manifest(web(), LINUX(), m)
    except e:
        caught = Optional[ManifestError](e)
    if not caught:
        raise Error("the manifest was taken")
    return caught.take()


def _assert_refused(m: Manifest, kind: Int, said: String, label: String = "") raises:
    var e = _refusal(m)
    assert_equal(e.kind, kind, msg=label)
    assert_equal(String(e), said, msg=label)


def _assert_passes(m: Manifest, label: String = "") raises:
    try:
        check_manifest(web(), LINUX(), m)
    except e:
        raise Error(String("refused: ") + String(e) + " " + label)


def _check_one(c: Container) -> Manifest:
    """The manifest whose run is the container's own unit."""
    return _with(_single(c), _one(c.unit))


def _unit(unit: String) -> Container:
    var c = container()
    c.unit = unit
    return c^


# Proves a container unit must be a .service of the service that is in run, and that
# no two containers share a unit; each refusal names the unit and the rule broken.
# Catches a container unit of another service, without a suffix, of a kind that is not
# a service, a template, or not in `run` passing; two containers of one unit passing.
def test_a_container_unit_is_a_service_of_the_service_in_run_and_no_other_containers() raises:
    _assert_passes(_check_one(_unit("web.service")))
    _assert_passes(_check_one(_unit("web-api@1.service")))
    var bads = List[String]("api.service", "web-api", "web@.service", "web@a b.service")
    var whys = List[String](NOT_THE_SERVICES, NOT_A_UNIT, BAD_INSTANCE, BAD_INSTANCE)
    for i in range(len(bads)):
        # Not in run either: the unit's own rule is the answer.
        _assert_refused(
            _with(_single(_unit(bads[i])), _one("web.service")),
            ManifestError.CONTAINER_UNIT,
            String("the container unit ") + _q(bads[i]) + " " + whys[i],
            bads[i],
        )
    _assert_refused(
        _check_one(_unit("web-api.socket")),
        ManifestError.CONTAINER_NOT_SERVICE,
        'the container unit "web-api.socket" is not a .service',
    )
    _assert_refused(
        _with(_single(_unit("web-api.service")), _one("web.service")),
        ManifestError.CONTAINER_NOT_RUN,
        'the container unit "web-api.service" is not in run',
    )
    var twice = List[Container]()
    twice.append(_unit("web-api.service"))
    twice.append(_unit("web-api.service"))
    _assert_refused(
        _with(twice, _one("web-api.service")),
        ManifestError.DUPLICATE_CONTAINER,
        'two containers have the unit "web-api.service"',
    )
    # The texts of the four refusals, built straight from their parts.
    assert_equal(
        String(ManifestError.container_not_service("web.socket")),
        'the container unit "web.socket" is not a .service',
    )
    assert_equal(
        String(ManifestError.container_not_run("web.service")),
        'the container unit "web.service" is not in run',
    )
    assert_equal(
        String(ManifestError.duplicate_container("web.service")),
        'two containers have the unit "web.service"',
    )
    assert_equal(
        String(ManifestError.container_unit("api.service", NOT_THE_SERVICES)),
        'the container unit "api.service" does not begin with the service name, alone or followed by `-`',
    )


def _port(host: UInt32, inside: UInt32) -> Container:
    var c = container()
    c.ports = List[Port](Port(host, inside, False))
    return c^


# Proves a host port is 1024 to 65535 and a container port 1 to 65535, both ends taking
# and the values beside them refused, each with its unit and port in the text.
# Catches a privileged or out-of-range host port passing, a container port of 0 or out of
# range passing, or a port at either end of its range refused.
def test_a_host_port_is_1024_to_65535_and_a_container_port_1_to_65535() raises:
    var host_ok = List[UInt32](1024, 65535)
    for i in range(len(host_ok)):
        _assert_passes(_check_one(_port(host_ok[i], 80)), String(host_ok[i]))
    var host_bad = List[UInt32](0, 80, 1023, 65536)
    for i in range(len(host_bad)):
        _assert_refused(
            _check_one(_port(host_bad[i], 80)),
            ManifestError.HOST_PORT,
            String('the container "web-api.service" publishes the host port ')
            + String(host_bad[i])
            + ", not 1024 to 65535",
            String(host_bad[i]),
        )
    var inside_ok = List[UInt32](1, 65535)
    for i in range(len(inside_ok)):
        _assert_passes(_check_one(_port(8080, inside_ok[i])), String(inside_ok[i]))
    var inside_bad = List[UInt32](0, 65536)
    for i in range(len(inside_bad)):
        _assert_refused(
            _check_one(_port(8080, inside_bad[i])),
            ManifestError.CONTAINER_PORT,
            String('the container "web-api.service" publishes the container port ')
            + String(inside_bad[i])
            + ", not 1 to 65535",
            String(inside_bad[i]),
        )


def _volume(host_path: String, container_path: String) -> Container:
    var c = container()
    c.volumes = List[Volume](Volume(host_path, container_path, True))
    return c^


# Proves a volume's host path is the service's data directory or below it, with no dot
# component and absolute, and its container path absolute; each refusal quotes the path.
# Catches a volume outside the service's data directory, beside it (`/var/lib/webx`), or
# with `..` passing; a relative container path passing; the data directory itself refused.
def test_a_volume_host_path_is_under_the_services_data_directory() raises:
    var good = List[String]("/var/lib/web", "/var/lib/web/data", "/var/lib/web/a/b")
    for i in range(len(good)):
        _assert_passes(_check_one(_volume(good[i], "/data")), good[i])
    var outside = List[String]("/var/lib/api/data", "/var/lib/webx", "/etc/web", "/")
    for i in range(len(outside)):
        _assert_refused(
            _check_one(_volume(outside[i], "/data")),
            ManifestError.VOLUME_OUTSIDE,
            String("the volume host path ") + _q(outside[i]) + " is not /var/lib/web or below it",
            outside[i],
        )
    var bads = List[String]("/var/lib/web/../api", "/var/lib/web/./data", "var/lib/web")
    var whys = List[String](DOT_COMPONENT, DOT_COMPONENT, NOT_ABSOLUTE)
    for i in range(len(bads)):
        _assert_refused(
            _check_one(_volume(bads[i], "/data")),
            ManifestError.VOLUME_HOST_PATH,
            String("the volume host path ") + _q(bads[i]) + " " + whys[i],
            bads[i],
        )
    _assert_refused(
        _check_one(_volume("/var/lib/web", "data")),
        ManifestError.VOLUME_CONTAINER_PATH,
        'the volume container path "data" is not absolute',
    )
    _assert_refused(
        _check_one(_volume("/var/lib/api", "/data")),
        ManifestError.VOLUME_OUTSIDE,
        'the volume host path "/var/lib/api" is not /var/lib/web or below it',
    )
    _assert_refused(
        _check_one(_volume("/var/lib/web/../a", "/d")),
        ManifestError.VOLUME_HOST_PATH,
        'the volume host path "/var/lib/web/../a" has a `.` or `..` component',
    )
    _assert_refused(
        _check_one(_volume("/var/lib/web", "d")),
        ManifestError.VOLUME_CONTAINER_PATH,
        'the volume container path "d" is not absolute',
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
