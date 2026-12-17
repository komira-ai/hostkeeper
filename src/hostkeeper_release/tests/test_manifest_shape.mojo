# =============================================================================
# test_manifest_shape.mojo -- a manifest's size, counts, min_hostkeeper,
# params and health URL.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/manifest/shape.rs: the rules every
# manifest keeps (`check_manifest`). A refusal is asserted by its kind constant
# and by its full text, by exact equality.
# =============================================================================

from std.testing import TestSuite, assert_equal

from proto_codec import encode_proto
from hostkeeper_proto.release import Container, Manifest, Param
from hostkeeper_release import (
    Installer,
    ManifestError,
    MAX_CONTAINERS,
    MAX_MANIFEST_BYTES,
    MAX_PARAMS,
    MAX_PLACE,
    MAX_RUN,
    check_manifest,
    check_manifest_for,
    min_hostkeeper,
)
from hostkeeper_testkit import (
    LINUX,
    bare_manifest,
    container,
    container_manifest,
    manifest,
    pad_manifest_to,
    place,
    placed_manifest,
    platform_of,
    text,
    web,
)


def _q(value: String) -> String:
    return String('"') + value + '"'


def _refusal(m: Manifest) raises -> ManifestError:
    """The error `m` is refused with on Linux; raises when it is taken."""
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


def _runs(count: Int) -> List[String]:
    var out = List[String]()
    for i in range(count):
        out.append(String("web-") + String(i) + ".service")
    return out^


def _repeat(piece: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += piece
    return out^


# Proves every installer's fixture manifest passes both the shared rules and its
# installer's rules, on the platform it is built for.
# Catches a rule that refuses a well-formed manifest of some installer.
def test_the_manifest_of_every_installer_passes_its_checks() raises:
    var installers = Installer.all()
    for i in range(len(installers)):
        var installer = installers[i]
        var m = manifest(installer.as_str())
        var platform = platform_of(installer.as_str())
        try:
            check_manifest(web(), platform, m)
        except e:
            raise Error(String("check refused ") + installer.as_str() + ": " + String(e))
        try:
            check_manifest_for(web(), platform, installer, m)
        except e:
            raise Error(String("check_for refused ") + installer.as_str() + ": " + String(e))


# Proves a manifest of exactly 16 KiB encoded passes and one byte more is refused
# with the size in the message.
# Catches a size limit off by one, or measured on something other than the encoding.
def test_a_manifest_of_16_kib_passes_and_one_byte_more_is_refused() raises:
    var at_limit = placed_manifest()
    pad_manifest_to(at_limit, MAX_MANIFEST_BYTES)
    assert_equal(len(encode_proto(at_limit)), 16 * 1024)
    _assert_passes(at_limit)

    var over = placed_manifest()
    pad_manifest_to(over, MAX_MANIFEST_BYTES + 1)
    _assert_refused(
        over,
        ManifestError.TOO_LARGE,
        "the manifest is 16385 bytes encoded, more than 16384",
    )


# Proves each of the four repeated fields (run, place, params, containers) takes its
# limit and refuses one more, with the count and the limit in the message.
# Catches a count limit off by one, or not applied to one of the four fields.
def test_each_count_limit_takes_its_limit_and_refuses_one_more() raises:
    var run = placed_manifest()
    run.run = _runs(MAX_RUN)
    _assert_passes(run)
    run.run = _runs(MAX_RUN + 1)
    _assert_refused(
        run,
        ManifestError.TOO_MANY,
        "the manifest has 65 run entries, more than 64",
    )

    var places = placed_manifest()
    places.place.clear()
    for i in range(MAX_PLACE):
        places.place.append(place("file", String("f/") + String(i), String("/opt/web/") + String(i)))
    _assert_passes(places)
    places.place.append(place("file", String("f/") + String(MAX_PLACE), String("/opt/web/") + String(MAX_PLACE)))
    _assert_refused(
        places,
        ManifestError.TOO_MANY,
        "the manifest has 257 place entries, more than 256",
    )

    var params = placed_manifest()
    var table = Dict[String, Param]()
    for i in range(MAX_PARAMS):
        table[String("p") + String(i)] = text("v")
    params.params = table^
    _assert_passes(params)
    params.params["one-more"] = text("v")
    _assert_refused(
        params,
        ManifestError.TOO_MANY,
        "the manifest has 65 params entries, more than 64",
    )

    var image = container_manifest()
    var units = List[String]()
    for i in range(MAX_CONTAINERS):
        units.append(String("web-c") + String(i) + ".service")
    var containers = List[Container]()
    for i in range(len(units)):
        var c = container()
        c.unit = units[i]
        containers.append(c^)
    image.run = units^
    image.containers = containers^
    _assert_passes(image)
    var extra = container()
    extra.unit = "web-c32.service"
    image.containers.append(extra^)
    _assert_refused(
        image,
        ManifestError.TOO_MANY,
        "the manifest has 33 containers entries, more than 32",
    )


# Proves a min_hostkeeper that is not major.minor.patch (empty, two parts, a suffix,
# a leading zero, a `v`) is refused with the bad text quoted, and the good one reads as 0.4.0.
# Catches a min_hostkeeper that is not a version passing, or one passing as absent.
def test_a_min_hostkeeper_that_is_not_major_minor_patch_is_refused() raises:
    var bads = List[String]("", "1.2", "1.2.3-rc1", "01.2.3", "v1.2.3")
    for i in range(len(bads)):
        var bad = bads[i]
        var m = bare_manifest()
        m.min_hostkeeper = bad
        _assert_refused(
            m,
            ManifestError.MIN_HOSTKEEPER,
            String("min_hostkeeper ")
            + _q(bad)
            + " is not major.minor.patch: three whole numbers without leading zeros or a suffix",
            bad,
        )
    var m = bare_manifest()
    assert_equal(String(min_hostkeeper(m)), "0.4.0")


# Proves the keys `updater`, `updater.x` and `updater.` are refused, keys that only
# begin with the word or hold it after a dot pass, and a param with no value is refused.
# Catches a key of the daemon's namespace passing, a key merely beginning with the word
# refused, or a param with no value passing.
def test_a_param_in_the_updater_namespace_or_without_a_value_is_refused() raises:
    var keys = List[String]("updater", "updater.staged_release", "updater.")
    for i in range(len(keys)):
        var key = keys[i]
        var m = placed_manifest()
        m.params[key] = text("x")
        _assert_refused(
            m,
            ManifestError.RESERVED_PARAM,
            String("the params key ")
            + _q(key)
            + " is in the namespace `updater.`, which only the daemon writes",
            key,
        )
    var beside = placed_manifest()
    beside.params["updaters"] = text("x")
    beside.params["my.updater"] = text("x")
    _assert_passes(beside)

    var empty = placed_manifest()
    empty.params["unset"] = Param(0, Optional[String](), Optional[Int64](), Optional[Float64](), Optional[Bool]())
    _assert_refused(
        empty,
        ManifestError.EMPTY_PARAM,
        'the params key "unset" holds no value: a string, an integer, a float or a boolean',
    )


def _with_url(url: String, run: List[String]) -> Manifest:
    var m = placed_manifest()
    m.health_url = Optional[String](url)
    m.run = run.copy()
    return m^


def _one(unit: String) -> List[String]:
    return List[String](unit)


def _two(first: String, second: String) -> List[String]:
    return List[String](first, second)


# Proves loopback literals (127.0.0.1, [::1], its long form, a `{port}` placeholder with
# an instance run unit) pass; localhost, a documentation address, https and 127.0.0.2
# are refused as not loopback; a URL with no `://` is refused with its syntax phrase;
# and `{port}` needs every run unit to be an instance with a port.
# Catches a health URL to another host, by another scheme, or not a URL, passing; a loopback
# spelling refused; a `{port}` passing with a run unit that has no port.
def test_a_health_url_must_be_http_to_a_loopback_literal() raises:
    var good = List[String](
        "http://127.0.0.1:8080/healthz",
        "http://[::1]:8080/healthz",
        "http://[0:0:0:0:0:0:0:1]/",
        "http://127.0.0.1:{port}/healthz",
    )
    for i in range(len(good)):
        _assert_passes(_with_url(good[i], _one("web@8080.service")), good[i])
    var not_loopback = List[String](
        "http://localhost:8080/",
        "http://192.0.2.10:8080/",
        "https://127.0.0.1:8080/",
        "http://127.0.0.2/",
    )
    for i in range(len(not_loopback)):
        var url = not_loopback[i]
        _assert_refused(
            _with_url(url, _one("web.service")),
            ManifestError.HEALTH_URL,
            String("health_url ")
            + _q(url)
            + " is not an http:// URL to a loopback address (127.0.0.1 or [::1])",
            url,
        )
    _assert_refused(
        _with_url("127.0.0.1:8080", List[String]()),
        ManifestError.HEALTH_URL,
        'health_url "127.0.0.1:8080" has no `://`',
    )
    _assert_refused(
        _with_url("http://localhost/", List[String]()),
        ManifestError.HEALTH_URL,
        'health_url "http://localhost/" is not an http:// URL to a loopback address (127.0.0.1 or [::1])',
    )

    var placeholder = "http://127.0.0.1:{port}/healthz"
    _assert_refused(
        _with_url(placeholder, _two("web@9301.service", "web.service")),
        ManifestError.HEALTH_URL,
        String("health_url ")
        + _q(placeholder)
        + ' has {port}, but the run unit "web.service" is not an instance with a port number',
    )
    _assert_passes(_with_url(placeholder, List[String]()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
