# =============================================================================
# test_manifest_paths.mojo -- `run` names and `place` entries: units of the
# service, by today's rules, and paths outside the prefixes hostkeeper and the
# system keep.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/manifest/paths.rs. A nested grammar
# error (a unit or a path rule) is part of the refusal's text.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_config import Platform, refused_prefixes
from hostkeeper_proto.release import Manifest, Place
from hostkeeper_release import ManifestError, check_manifest
from hostkeeper_testkit import LINUX, place, placed_manifest, web

comptime NOT_THE_SERVICES = "does not begin with the service name, alone or followed by `-`"
comptime NOT_A_UNIT = "is not a unit of a kind a package may carry (`.service`, `.socket`, `.timer`)"
comptime BAD_INSTANCE = "has an instance outside `A-Za-z0-9_.-`, 1 to 64 bytes"
comptime TOO_LONG = "is longer than 255 bytes, the most systemd takes for a unit name"
comptime DOT_COMPONENT = "has a `.` or `..` component"
comptime EMPTY_COMPONENT = "has an empty component (a doubled or a trailing slash)"
comptime EMPTY_PATH = "is empty"
comptime NOT_ABSOLUTE = "is not absolute"
comptime LABEL = "is not a launchd label of the service: "
comptime OTHER_LABEL = "it is neither the service name nor the service name, `.` and more"


def _q(value: String) -> String:
    return String('"') + value + '"'


def _with_run(run: List[String]) -> Manifest:
    var m = placed_manifest()
    m.run = run.copy()
    m.health_url = Optional[String]()
    m.place = List[Place]()
    return m^


def _with_place(places: List[Place]) -> Manifest:
    var m = placed_manifest()
    m.place = places.copy()
    return m^


def _one_place(kind: String, source: String, path: String) -> Manifest:
    var places = List[Place]()
    places.append(place(kind, source, path))
    return _with_place(places)


def _one(unit: String) -> List[String]:
    return List[String](unit)


def _refusal(platform: Platform, m: Manifest) raises -> ManifestError:
    """The error `m` is refused with on `platform`; raises when it is taken."""
    var caught = Optional[ManifestError]()
    try:
        check_manifest(web(), platform, m)
    except e:
        caught = Optional[ManifestError](e)
    if not caught:
        raise Error("the manifest was taken")
    return caught.take()


def _assert_refused(
    platform: Platform, m: Manifest, kind: Int, said: String, label: String = ""
) raises:
    var e = _refusal(platform, m)
    assert_equal(e.kind, kind, msg=label)
    assert_equal(String(e), said, msg=label)


def _assert_passes(platform: Platform, m: Manifest, label: String = "") raises:
    try:
        check_manifest(web(), platform, m)
    except e:
        raise Error(String("refused: ") + String(e) + " " + label)


def _repeat(piece: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += piece
    return out^


def _starts_with(text: String, prefix: String) -> Bool:
    var t = text.as_bytes()
    var p = prefix.as_bytes()
    if len(p) > len(t):
        return False
    for i in range(len(p)):
        if t[i] != p[i]:
            return False
    return True


# Proves on Linux a run entry is a systemd unit of the service: its own units, a
# timer, an instance and a socket pass; another service, no suffix, an unknown or
# not-allowed kind, a template, a bad instance and a name over 255 bytes are refused
# with the rule in the text.
# Catches a run unit of another service, without a unit suffix, of a kind a package may
# not carry, a template, or with a bad instance passing; a unit of the service refused.
def test_on_linux_a_run_entry_is_a_systemd_unit_of_the_service() raises:
    var good = List[String]("web.service", "web-cache.timer", "web@9301.service", "web.socket")
    for i in range(len(good)):
        _assert_passes(LINUX(), _with_run(_one(good[i])), good[i])
    var long = String("web-") + _repeat("a", 250) + ".service"
    var bads = List[String](
        "api.service",
        "webx.service",
        "web",
        "web.worker",
        "web.mount",
        "",
        "web@.service",
        "web@a b.service",
        "web@a@b.service",
        long,
    )
    var whys = List[String](
        NOT_THE_SERVICES,
        NOT_THE_SERVICES,
        NOT_A_UNIT,
        NOT_A_UNIT,
        NOT_A_UNIT,
        NOT_A_UNIT,
        BAD_INSTANCE,
        BAD_INSTANCE,
        BAD_INSTANCE,
        TOO_LONG,
    )
    for i in range(len(bads)):
        _assert_refused(
            LINUX(),
            _with_run(_one(bads[i])),
            ManifestError.RUN_UNIT,
            String("the run entry ") + _q(bads[i]) + " " + whys[i],
            bads[i],
        )
    _assert_refused(
        LINUX(),
        _with_run(_one("api.service")),
        ManifestError.RUN_UNIT,
        'the run entry "api.service" does not begin with the service name, alone or followed by `-`',
    )


# Proves on macOS a run entry is a launchd label of the service (the name, or the name
# and a dot and more) and anything else is refused with the label rule's reason.
# Catches a run entry that is not a launchd label of the service passing, or a label of
# the service refused.
def test_on_macos_a_run_entry_is_a_launchd_label_of_the_service() raises:
    var good = List[String]("web", "web.worker", "web.a-b_c")
    for i in range(len(good)):
        _assert_passes(Platform.MACOS_ARM64, _with_run(_one(good[i])), good[i])
    var bads = List[String]("api.worker", "web-worker", "web.", "web@1", "")
    var reasons = List[String](
        OTHER_LABEL,
        OTHER_LABEL,
        OTHER_LABEL,
        "it has a character outside `A-Za-z0-9._-`",
        "it is empty",
    )
    for i in range(len(bads)):
        _assert_refused(
            Platform.MACOS_ARM64,
            _with_run(_one(bads[i])),
            ManifestError.RUN_UNIT,
            String("the run entry ") + _q(bads[i]) + " " + LABEL + reasons[i],
            bads[i],
        )


# Proves a place source must be a relative path of plain names and a kind must be
# unit or file, and the texts of the two refusals.
# Catches a place source that leaves the tree or names an absolute path passing, a kind
# other than unit or file passing.
def test_a_place_source_is_relative_and_a_kind_is_unit_or_file() raises:
    var bads = List[String]("../etc/shadow", "files/./web.conf", "/etc/passwd", "")
    var whys = List[String](DOT_COMPONENT, DOT_COMPONENT, EMPTY_COMPONENT, EMPTY_PATH)
    for i in range(len(bads)):
        _assert_refused(
            LINUX(),
            _one_place("file", bads[i], "/etc/web/web.conf"),
            ManifestError.PLACE_SOURCE,
            String("the place source ") + _q(bads[i]) + " " + whys[i],
            bads[i],
        )
    _assert_refused(
        LINUX(),
        _one_place("link", "files/a", "/etc/web/a"),
        ManifestError.PLACE_KIND,
        'the place entry "files/a" has the kind "link", neither unit nor file',
    )
    assert_equal(
        String(ManifestError.place_kind("files/a", "link")),
        'the place entry "files/a" has the kind "link", neither unit nor file',
    )
    assert_equal(
        String(ManifestError.place_source("../x", DOT_COMPONENT)),
        'the place source "../x" has a `.` or `..` component',
    )


# Proves on Linux a placed unit is a unit file of the service (a unit, a template, a
# timer) and anything else is refused with the unit rule; on macOS it is the plist of a
# label of the service and a `.service` or another service's plist is refused.
# Catches on Linux a placed unit of another service, without a suffix, a plist, or with a
# bad instance passing; a unit or a template of the service refused. On macOS, a placed
# unit that is not the plist of a label of the service passing.
def test_a_placed_unit_is_a_unit_file_of_the_service_for_its_platform() raises:
    var linux_good = List[String]("web.service", "web@.service", "web-cache.timer")
    for i in range(len(linux_good)):
        _assert_passes(LINUX(), _one_place("unit", "units/u", linux_good[i]), linux_good[i])
    var linux_bad = List[String]("api.service", "web", "web.plist", "web@a/b.service")
    var linux_why = List[String](NOT_THE_SERVICES, NOT_A_UNIT, NOT_A_UNIT, BAD_INSTANCE)
    for i in range(len(linux_bad)):
        _assert_refused(
            LINUX(),
            _one_place("unit", "units/u", linux_bad[i]),
            ManifestError.PLACE_UNIT,
            String("the unit place path ") + _q(linux_bad[i]) + " " + linux_why[i],
            linux_bad[i],
        )
    var mac_good = List[String]("web.plist", "web.worker.plist")
    for i in range(len(mac_good)):
        _assert_passes(Platform.MACOS_ARM64, _one_place("unit", "units/u", mac_good[i]), mac_good[i])
    var mac_bad = List[String]("api.plist", "web.service")
    var mac_why = List[String](
        String(LABEL) + OTHER_LABEL,
        String(LABEL) + "a plist file is named `<label>.plist`",
    )
    for i in range(len(mac_bad)):
        _assert_refused(
            Platform.MACOS_ARM64,
            _one_place("unit", "units/u", mac_bad[i]),
            ManifestError.PLACE_UNIT,
            String("the unit place path ") + _q(mac_bad[i]) + " " + mac_why[i],
            mac_bad[i],
        )
    assert_equal(
        String(ManifestError.place_unit("web", NOT_A_UNIT)),
        'the unit place path "web" is not a unit of a kind a package may carry (`.service`, `.socket`, `.timer`)',
    )


# Proves a placed file under any refused prefix, or at one, is refused naming the prefix;
# a path beside a prefix passes unless it is still below /var/lib; and a path that is not
# absolute, has a dot component or a systemd prefix is refused with the path rule.
# Catches a placed file under any refused prefix, or at one, passing; a path beside a
# prefix (`/usrx`, not `/usr`) refused; a path that is not absolute passing.
def test_a_placed_file_is_absolute_and_outside_every_refused_prefix() raises:
    var prefixes = refused_prefixes()
    for i in range(len(prefixes)):
        var prefix = prefixes[i]
        var paths = List[String](prefix, prefix + "/web/a.conf")
        for j in range(len(paths)):
            # `/var/lib/hostkeeper` and `/var/lib/updater` come before `/var/lib`.
            _assert_refused(
                LINUX(),
                _one_place("file", "files/a", paths[j]),
                ManifestError.RESERVED_PATH,
                String("the file place path ")
                + _q(paths[j])
                + " is "
                + prefix
                + " or below it, where a package may not place a file",
                paths[j],
            )
        var beside = prefix + "x/a.conf"
        # Beside `/var/lib/hostkeeper` is still below `/var/lib`.
        if _starts_with(beside, "/var/lib/"):
            _assert_refused(
                LINUX(),
                _one_place("file", "files/a", beside),
                ManifestError.RESERVED_PATH,
                String("the file place path ")
                + _q(beside)
                + " is /var/lib or below it, where a package may not place a file",
                beside,
            )
        else:
            _assert_passes(LINUX(), _one_place("file", "files/a", beside), beside)
    _assert_refused(
        LINUX(),
        _one_place("file", "files/a", "/var/lib/web/a"),
        ManifestError.RESERVED_PATH,
        'the file place path "/var/lib/web/a" is /var/lib or below it, where a package may not place a file',
    )
    assert_equal(
        String(ManifestError.reserved_path("/usr/bin/web", "/usr")),
        'the file place path "/usr/bin/web" is /usr or below it, where a package may not place a file',
    )
    var bads = List[String]("etc/web/a.conf", "/etc/web/../a", "-/etc/a")
    var whys = List[String](NOT_ABSOLUTE, DOT_COMPONENT, String("starts with '-', a systemd prefix"))
    for i in range(len(bads)):
        _assert_refused(
            LINUX(),
            _one_place("file", "files/a", bads[i]),
            ManifestError.PLACE_PATH,
            String("the file place path ") + _q(bads[i]) + " " + whys[i],
            bads[i],
        )
    assert_equal(
        String(ManifestError.place_path("etc", NOT_ABSOLUTE)),
        'the file place path "etc" is not absolute',
    )


# Proves two place entries of one path are refused, for two files and for two units,
# naming the path.
# Catches two place entries of one path passing, which would link one path twice.
def test_two_place_entries_of_one_path_are_refused() raises:
    var twice = List[Place]()
    twice.append(place("file", "files/a", "/etc/web/a.conf"))
    twice.append(place("file", "files/b", "/etc/web/a.conf"))
    _assert_refused(
        LINUX(),
        _with_place(twice),
        ManifestError.DUPLICATE_PLACE,
        'two place entries have the path "/etc/web/a.conf"',
    )
    var units = List[Place]()
    units.append(place("unit", "units/a", "web.service"))
    units.append(place("unit", "units/b", "web.service"))
    _assert_refused(
        LINUX(),
        _with_place(units),
        ManifestError.DUPLICATE_PLACE,
        'two place entries have the path "web.service"',
    )
    assert_equal(
        String(ManifestError.duplicate_place("web.service")),
        'two place entries have the path "web.service"',
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
