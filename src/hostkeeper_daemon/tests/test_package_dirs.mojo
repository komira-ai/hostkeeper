# =============================================================================
# test_package_dirs.mojo -- the start's setting of the package directories' modes to the store's layout: the packages directory
# and each service directory 0711 (passed through by every user, listed by root alone), each version an installer published 0700
# (root's alone), each version an earlier release unpacked from hostkeeper's own archive 0555 (the tree its service runs from, as
# its own user), and the apt work and mirror parents 0700; what it set is said in one log line, and what is below a version (its
# tree digest) is left as it was. The run units the archive enabled of a service whose archive version the start opened are
# started again. A published version given its mode so is rolled back to as before, on Linux (apt).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/package_dirs.rs (8 of its 9 tests):
# the_start_gives_the_directories_an_earlier_release_left_open_the_layouts_modes,
# the_start_opens_again_an_archive_version_a_release_closed_to_root, only_the_archives_own_shape_is_an_archive_version,
# the_start_says_what_it_set_in_one_line_and_a_repeat_says_nothing,
# a_package_directory_that_cannot_be_looked_into_is_an_alert_and_the_start_goes_on,
# an_apt_version_closed_at_the_start_is_rolled_back_to_from_its_sealed_copy,
# the_start_starts_again_the_enabled_units_of_an_archive_version_it_opened and
# an_archive_unit_that_cannot_be_started_is_an_alert_and_the_start_goes_on.
#
# Not ported: a_pkg_version_closed_at_the_start_is_rolled_back_to_from_its_kept_pkg. It rolls a Mac service back from its kept
# `.pkg` through `support_macos_pkg` (the `macos-pkg` installer's receipts), which this daemon does not have until the macOS
# installer (step H29).
#
# The permission case of the alert test (a version directory of mode 0600) holds as it does in the Rust test: for a test that does
# not run as root. A directory of the archive's 0555 modes cannot be removed by its owner, so the tests that make them end with the
# directory opened again (`_Removable`, which the Rust test calls `Removable`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed.fakes import Event, UnitCall
from hostkeeper_proto.agent import Order
from hostkeeper_steps._sys import chmod, join, list_names, lstat, mkdir_p, readlink, symlink, unlink_if_there, write_private
from hostkeeper_steps.artifact import tree_digest
from libc.path_calls import FileKind

from hostkeeper_daemon.alerts import ALERT_START, alert_line
from hostkeeper_daemon.boot_types import BootReport
from hostkeeper_daemon.package_dirs import ModeSet, PackageDirs, set_dirs, set_package_dirs
from hostkeeper_daemon.repository_ports import parent_path
from hostkeeper_daemon.run_units import start_run_units
from hostkeeper_daemon.start import startup
from hostkeeper_daemon.testing_apt import (
    APT_SERVICE,
    StdApt,
    apt_entry,
    linked,
    open_up,
    package,
)
from hostkeeper_daemon.testing_assert import alerting, lines, succeeded
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_orders import force_order, install_order, own_version, update_order, with_entry
from hostkeeper_daemon.testing_rig import PlainRig, RigDir


# The permission bits of `path`, not followed.
def _mode(path: String) raises -> Int:
    var found = lstat(path)
    assert_true(Bool(found), msg=path + " is there")
    return found.value().mode & 0o7777


# `path` with `text`, mode `mode`; its directory made.
def _put(path: String, text: String, mode: Int) raises:
    mkdir_p(parent_path(path))
    write_private(path, text.as_bytes())
    chmod(path, mode)


def _is_dir(path: String) raises -> Bool:
    var found = lstat(path)
    return Bool(found) and found.value().kind == FileKind.DIRECTORY


def _ms(path: String, mode: Int) -> ModeSet:
    return ModeSet(path, mode)


def _show(done: PackageDirs) -> String:
    var text = String("set:")
    for i in range(len(done.set)):
        text += " " + done.set[i].path + "=" + String(done.set[i].mode)
    text += "; opened:"
    for i in range(len(done.opened)):
        text += " " + done.opened[i]
    return text^


def _has(done: List[ModeSet], path: String, mode: Int) -> Bool:
    for i in range(len(done)):
        if done[i].path == path and done[i].mode == mode:
            return True
    return False


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _assert_names(got: List[String], wanted: List[String]) raises:
    assert_equal(len(got), len(wanted), String(len(got)) + " names, not " + String(len(wanted)))
    for i in range(len(wanted)):
        assert_equal(got[i], wanted[i])


# The apt work directories' parent and the mirrors' parent of `packages_dir`, beside it.
def _beside(packages_dir: String) -> List[String]:
    var state = parent_path(packages_dir)
    return _names(join(state, "apt"), join(state, "mirror"))


# The version `version` of `service` as an installer publishes it (a `target.json`, the `artifact` and a `tree/` with a file),
# its seal 0444 and `current` naming it; its directory mode `top`. Answers the version directory.
def _published(packages: String, service: String, version: String, top: Int) raises -> String:
    var dir = join(join(packages, service), version)
    _put(join(dir, "target.json"), "{}", 0o400)
    _put(join(dir, "artifact"), "the package's bytes", 0o400)
    _put(join(dir, "tree/usr/bin/tool"), "#!/bin/sh\n", 0o755)
    for sub in _names("tree", "tree/usr", "tree/usr/bin"):
        chmod(join(dir, sub), 0o755)
    return _sealed(dir, service, version, top)


# The version `version` of `service` as hostkeeper's archive unpacked it: its `manifest.toml`, `bin/` with the program and
# `units/` with its unit, every directory and the program 0555 and every other file 0444; its seal 0444 and `current` naming it;
# its directory mode `top`. Answers the version directory.
def _archive(packages: String, service: String, version: String, top: Int) raises -> String:
    var dir = join(join(packages, service), version)
    _put(join(dir, "manifest.toml"), "schema = 1\n", 0o444)
    _put(join(dir, "bin/" + service), "#!/bin/sh\n", 0o555)
    _put(join(dir, "units/unit.service"), "[Service]\n", 0o444)
    for sub in _names("bin", "units"):
        chmod(join(dir, sub), 0o555)
    return _sealed(dir, service, version, top)


# Writes the seal of the version `dir` (0444) and `current` naming it, then sets the version directory to `top`.
def _sealed(dir: String, service: String, version: String, top: Int) raises -> String:
    var service_dir = parent_path(dir)
    _put(join(service_dir, version + ".seal"), "{}", 0o444)
    if not lstat(join(service_dir, "current")):
        symlink(version, join(service_dir, "current"))
    chmod(dir, top)
    return dir.copy()


# What an earlier release left on a host: the service `web` with a published version `1.0.0` and a publish under way
# (`.stage-left`), the service `hello` with an archive version `0.1.92`, a file beside the services, and the apt work and mirror
# parents; every directory of the store `dirs`, each published version and the stage `version`, each archive version `archived`.
# Answers the versions `[web, hello]`.
def _left(packages: String, dirs: Int, version: Int, archived: Int) raises -> List[String]:
    var web = _published(packages, "web", "1.0.0", version)
    var stage = join(packages, "web/.stage-left")
    mkdir_p(stage)
    chmod(stage, version)
    var hello = _archive(packages, "hello", "0.1.92", archived)
    _put(join(packages, "not-a-service"), "x", 0o644)
    var beside = _beside(packages)
    for i in range(len(beside)):
        mkdir_p(join(beside[i], "web"))
        chmod(join(beside[i], "web"), 0o755)
        chmod(beside[i], dirs)
    for service in _names("web", "hello"):
        chmod(join(packages, service), dirs)
    chmod(packages, dirs)
    return _names(web, hello)


# What the release before the closing left: everything open (0755, versions 0555).
def _left_open(packages: String) raises -> List[String]:
    return _left(packages, 0o755, 0o555, 0o555)


# What the release that closed the store to root left: every directory 0700, the archive version too, as on the hosts whose
# service run as its own user could not start again.
def _left_closed(packages: String) raises -> List[String]:
    return _left(packages, 0o700, 0o700, 0o700)


# Makes every directory below its packages directory writable by its owner again when dropped, so that the scratch directory can
# be removed whether the test passed or failed: an archive version is 0555 after the start, and its entries cannot be unlinked by a
# user that is not root. It holds the rig's directory, which goes after it.
struct _Removable(Movable):
    var dir: RigDir

    def __init__(out self, dir: RigDir):
        self.dir = dir.copy()

    def __deinit__(deinit self):
        try:
            open_up(self.dir.join("packages"))
        except:
            pass


# The digests of the trees of `versions`.
def _digests(versions: List[String]) raises -> List[String]:
    var out = List[String]()
    for i in range(len(versions)):
        out.append(tree_digest(versions[i]))
    return out^


def _assert_same_digests(versions: List[String], digests: List[String]) raises:
    for i in range(len(versions)):
        assert_equal(tree_digest(versions[i]), digests[i], versions[i])


# Proves a start that finds an earlier release's open package directories gives them the layout's modes: after the start, the
# packages and service directories are 0711, the published version and the publish under way 0700, the archive version is left
# 0555, each seal (0444) 0400 and a file beside the services (0644) 0600, and the apt work and mirror parents are 0700, each listed
# in the report with its mode, outermost first; no archive version is said opened; what is below each version keeps its modes, so
# the tree digests are the same; `current` and a directory below a closed parent are left as they are; and a second start sets
# nothing. Catches a start that leaves an earlier release's open package directories readable or listable by other users, closes
# an archive version its service runs from, or changes what a seal holds.
def test_the_start_gives_the_directories_an_earlier_release_left_open_the_layouts_modes() raises:
    var rig = PlainRig.new("modes-open", NoHook())
    var guard = _Removable(rig.dir)
    var versions = _left_open(rig.packages_dir)
    var web = versions[0].copy()
    var hello = versions[1].copy()
    var digests = _digests(versions)
    var beside = _beside(rig.packages_dir)

    var started = startup(rig.settings(), rig.ports(), own_version())

    var p = rig.packages_dir.copy()
    var set = List[ModeSet]()
    set.append(_ms(p, 0o711))
    set.append(_ms(join(p, "hello"), 0o711))
    set.append(_ms(join(p, "hello/0.1.92.seal"), 0o400))
    set.append(_ms(join(p, "not-a-service"), 0o600))
    set.append(_ms(join(p, "web"), 0o711))
    set.append(_ms(join(p, "web/.stage-left"), 0o700))
    set.append(_ms(web, 0o700))
    set.append(_ms(join(p, "web/1.0.0.seal"), 0o400))
    set.append(_ms(beside[0], 0o700))
    set.append(_ms(beside[1], 0o700))
    var want = PackageDirs(set^, List[String]())
    var report = started.boot_report()
    assert_true(report.package_dirs == want, _show(report.package_dirs))
    assert_equal(_mode(hello), 0o555)
    assert_equal(len(report.archive_units_started), 0)
    _assert_same_digests(versions, digests)
    assert_equal(_mode(join(web, "artifact")), 0o400)
    assert_equal(_mode(join(hello, "bin/hello")), 0o555)
    assert_equal(_mode(join(p, "web/1.0.0.seal")), 0o400)
    assert_equal(readlink(join(p, "web/current")), "1.0.0")
    assert_equal(_mode(join(beside[0], "web")), 0o755, "below the closed parent")
    started^.end()

    var again = startup(rig.settings(), rig.ports(), own_version())
    assert_true(again.boot_report().package_dirs == PackageDirs(), _show(again.boot_report().package_dirs))
    again^.end()
    _ = guard^


# Proves a start that finds an archive version a release closed to root opens it again, so that the service run from it as its
# own user can start (`status=203/EXEC`): after the start, the packages and service directories are 0711 and the archive version
# 0555, the seals and the file beside the services are closed to their owner, the report says so and names its service opened; the
# published version, the publish under way and the apt work and mirror parents stay 0700 (none is listed); the digests are the
# same; and a second start sets nothing and opens nothing. Catches a start that keeps an archive version closed to root.
def test_the_start_opens_again_an_archive_version_a_release_closed_to_root() raises:
    var rig = PlainRig.new("modes-closed", NoHook())
    var guard = _Removable(rig.dir)
    var versions = _left_closed(rig.packages_dir)
    var web = versions[0].copy()
    var hello = versions[1].copy()
    var digests = _digests(versions)

    var started = startup(rig.settings(), rig.ports(), own_version())

    var p = rig.packages_dir.copy()
    var set = List[ModeSet]()
    set.append(_ms(p, 0o711))
    set.append(_ms(join(p, "hello"), 0o711))
    set.append(_ms(hello, 0o555))
    set.append(_ms(join(p, "hello/0.1.92.seal"), 0o400))
    set.append(_ms(join(p, "not-a-service"), 0o600))
    set.append(_ms(join(p, "web"), 0o711))
    set.append(_ms(join(p, "web/1.0.0.seal"), 0o400))
    var want = PackageDirs(set^, _names("hello"))
    var report = started.boot_report()
    assert_true(report.package_dirs == want, _show(report.package_dirs))
    assert_equal(_mode(web), 0o700)
    _assert_same_digests(versions, digests)
    started^.end()

    var again = startup(rig.settings(), rig.ports(), own_version())
    assert_true(again.boot_report().package_dirs == PackageDirs(), _show(again.boot_report().package_dirs))
    again^.end()
    _ = guard^


# Proves a version is taken for an archive version, and opened, on the archive's own shape alone (a regular `manifest.toml` and no
# `target.json`): a version with both, one whose `manifest.toml` is a directory, one whose `manifest.toml` is a link to a file, and
# an empty one are each made 0700 from 0555; a link in the service directory is left as it is, its seal (0444) is closed to 0400;
# and nothing is said opened. Catches a version taken for an archive version on anything else.
def test_only_the_archives_own_shape_is_an_archive_version() raises:
    var rig = PlainRig.new("modes-kinds", NoHook())
    var guard = _Removable(rig.dir)
    var packages = rig.packages_dir.copy()
    var odd = join(packages, "odd")
    var both = _archive(packages, "odd", "1.0.0", 0o755)
    _put(join(both, "target.json"), "{}", 0o400)
    mkdir_p(join(odd, "2.0.0/manifest.toml"))
    _put(join(odd, "3.0.0/real.toml"), "schema = 1\n", 0o444)
    symlink("real.toml", join(odd, "3.0.0/manifest.toml"))
    mkdir_p(join(odd, "4.0.0"))
    for version in _names("1.0.0", "2.0.0", "3.0.0", "4.0.0"):
        chmod(join(odd, version), 0o555)
    chmod(odd, 0o711)
    chmod(packages, 0o711)

    var done = set_dirs(packages, List[String]())

    var want = List[ModeSet]()
    want.append(_ms(join(odd, "1.0.0"), 0o700))
    want.append(_ms(join(odd, "1.0.0.seal"), 0o400))
    want.append(_ms(join(odd, "2.0.0"), 0o700))
    want.append(_ms(join(odd, "3.0.0"), 0o700))
    want.append(_ms(join(odd, "4.0.0"), 0o700))
    assert_true(done.set == want, _show(PackageDirs(done.set.copy(), done.opened.copy())))
    assert_equal(len(done.opened), 0)
    assert_equal(len(done.failed), 0)
    assert_equal(readlink(join(odd, "current")), "1.0.0")
    assert_equal(_mode(join(odd, "1.0.0.seal")), 0o400)
    _ = guard^


# Proves the setting is said once and as it is: the log line names every directory it set with its mode, in order, and a second
# setting logs nothing. Catches the setting passing unsaid, saying something else, or saying it twice.
def test_the_start_says_what_it_set_in_one_line_and_a_repeat_says_nothing() raises:
    var rig = PlainRig.new("modes-log", NoHook())
    var guard = _Removable(rig.dir)
    var versions = _left_closed(rig.packages_dir)
    var hello = versions[1].copy()
    var pair = alerting(rig.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()

    var done = set_package_dirs(daemon.ctx)

    var p = rig.packages_dir.copy()
    var named = List[String]()
    named.append(p + "=0711")
    named.append(join(p, "hello") + "=0711")
    named.append(hello + "=0555")
    named.append(join(p, "hello/0.1.92.seal") + "=0400")
    named.append(join(p, "not-a-service") + "=0600")
    named.append(join(p, "web") + "=0711")
    named.append(join(p, "web/1.0.0.seal") + "=0400")
    _assert_names(done.opened, _names("hello"))
    var paths = String()
    for i in range(len(named)):
        if i > 0:
            paths += " "
        paths += named[i]
    _assert_names(
        lines(log),
        _names(
            "hostkeeper daemon: level=info set the package directories an earlier release left otherwise to the modes of the"
            " store's layout: "
            + paths
        ),
    )

    var again = set_package_dirs(daemon.ctx)
    assert_true(again == PackageDirs(), _show(again))
    assert_equal(len(lines(log)), 1)
    _ = guard^


# Proves a directory that cannot be given its mode passes neither unsaid nor stops the setting: a version whose top cannot be
# looked at (mode 0600: listed, not searched) is named in the one alert `start_incomplete`, with why, and left as it is, and the
# setting goes on to the rest; a packages directory below a file is a failure too, and nothing more. A host with no packages
# directory sets nothing and says nothing. Catches a failure that passes unsaid or stops the start's setting.
def test_a_package_directory_that_cannot_be_looked_into_is_an_alert_and_the_start_goes_on() raises:
    var rig = PlainRig.new("modes-alert", NoHook())
    var guard = _Removable(rig.dir)
    var versions = _left_open(rig.packages_dir)
    var web = versions[0].copy()
    var unsearchable = join(rig.packages_dir, "db/1.0.0")
    _put(join(unsearchable, "target.json"), "{}", 0o400)
    chmod(unsearchable, 0o600)
    var pair = alerting(rig.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()

    var done = set_package_dirs(daemon.ctx)

    chmod(unsearchable, 0o700)
    assert_true(_has(done.set, web, 0o700), _show(done))
    for i in range(len(done.set)):
        assert_true(done.set[i].path != unsearchable, unsearchable + " was set")
    var denied = "Permission denied (os error 13)"
    var said = lines(log)
    assert_equal(len(said), 2, String(len(said)) + " lines")
    assert_equal(
        said[1],
        alert_line(
            String(ALERT_START),
            "a package directory was not given the mode of the store's layout: " + unsearchable + ": " + denied,
        ),
    )

    var below_a_file = join(rig.packages_dir, "not-a-service/packages")
    var failed = set_dirs(below_a_file, List[String]())
    assert_equal(len(failed.failed), 1)
    assert_equal(failed.failed[0].path, below_a_file)

    var empty = PlainRig.new("modes-nothing", NoHook())
    assert_false(Bool(lstat(empty.packages_dir)), "no packages directory")
    var empty_pair = alerting(empty.daemon())
    var empty_daemon = empty_pair[0].copy()
    var empty_log = empty_pair[1].copy()
    var none = set_package_dirs(empty_daemon.ctx)
    assert_true(none == PackageDirs(), _show(none))
    assert_equal(len(lines(empty_log)), 0)
    _ = guard^


# Opens the packages directory, the service directory and each version directory of `service` as an earlier release left them
# (0755, 0755, 0555).
def _open_as_before(packages: String, service: String) raises:
    var dir = join(packages, service)
    for name in list_names(dir):
        var path = join(dir, name)
        if _is_dir(path):
            chmod(path, 0o555)
    chmod(dir, 0o755)
    chmod(packages, 0o755)


# The order to install `version` of the service from `package_version`, pinned to `pin`.
def _install_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    return with_entry(install_order(APT_SERVICE, version, pin, order_try), apt_entry(package_version, pin))


# The order to update the service to `version` from `package_version`, pinned to `pin`.
def _update_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    return with_entry(update_order(APT_SERVICE, version, pin, order_try), apt_entry(package_version, pin))


# Proves a version closed by the start can still be rolled back to: an apt service at 2.0.0 with 1.0.0 kept, its directories
# opened as an earlier release left them, is given the layout's modes by the start (the kept version 0700), and a force to 1.0.0
# then installs it from its sealed copy, with nothing fetched, and the directories keep the layout's modes. Catches a version
# closed by the start that can no longer be rolled back to.
def test_an_apt_version_closed_at_the_start_is_rolled_back_to_from_its_sealed_copy() raises:
    var apt = StdApt.new("modes-apt-rollback")
    var one = apt.publish(package("1.0.0-1"))
    var two = apt.publish(package("2.0.0-1"))
    var daemon = apt.daemon()
    assert_equal(daemon.order(_install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    assert_equal(daemon.order(_update_of("2.0.0", "2.0.0-1", two, 2)), succeeded())
    _ = daemon^
    _open_as_before(apt.rig.packages_dir, APT_SERVICE)

    var started = startup(apt.rig.settings(), apt.ports(), own_version())
    var kept = join(join(apt.rig.packages_dir, APT_SERVICE), "1.0.0")
    var set = started.boot_report().package_dirs.set.copy()
    assert_true(_has(set, kept, 0o700), _show(PackageDirs(set.copy(), List[String]())))
    apt.host.empty_repositories()
    var calls = len(apt.host.calls())
    var order = with_entry(force_order(APT_SERVICE, "1.0.0", one, 3, 0), apt_entry("1.0.0-1", one))

    assert_equal(started.daemon.order(order), succeeded())

    var after = apt.host.calls()
    var fetched = False
    for i in range(calls, len(after)):
        if after[i].label == "apt-get update" or after[i].label == "apt-get download":
            fetched = True
    assert_false(fetched, "nothing was fetched")
    var now = apt.host.installed(APT_SERVICE)
    assert_true(Bool(now), "the package is installed")
    assert_equal(now.value().version, "1.0.0-1")
    assert_true(now.value().held, "and held")
    var current = linked(apt, "current")
    assert_true(Bool(current), "current")
    assert_equal(current.value(), "1.0.0")
    assert_equal(_mode(apt.rig.packages_dir), 0o711)
    assert_equal(_mode(join(apt.rig.packages_dir, APT_SERVICE)), 0o711)
    assert_equal(_mode(kept), 0o700)
    started^.end()
    _ = apt^


# The host path of the archive unit `unit` in the rig's unit directory, and of its `WantedBy=` link.
def _unit_at(unit: String) -> String:
    return "/units/" + unit


def _wants_at(unit: String) -> String:
    return "/units/multi-user.target.wants/" + unit


# One entry of the `paths` of `placed.json`, as the release before the native installers wrote it.
def _path_entry(service: String, kind: String, link_target: String) -> String:
    return (
        '{"service": "'
        + service
        + '", "version": "0.1.92", "kind": "'
        + kind
        + '", "state": "placed", "link_target": "'
        + link_target
        + '"}'
    )


# The entries of the `paths` of `placed.json` of some services: each a path and its JSON text.
struct _Paths(Copyable, Movable):
    var keys: List[String]
    var values: List[String]

    def __init__(out self):
        self.keys = List[String]()
        self.values = List[String]()

    def add(mut self, key: String, value: String):
        self.keys.append(key.copy())
        self.values.append(value.copy())


# Records in `placed.json`'s paths, and puts on the rig's host, what an archive version of `service` placed for each of `enabled`
# (its unit, a link into `current/units/`, and its `WantedBy=` link); for each of `listed`, the record's entries only.
def _place_archive_units(rig: PlainRig, service: String, enabled: List[String], listed: List[String]) raises -> _Paths:
    var paths = _Paths()
    var units = enabled.copy()
    units.extend(listed.copy())
    for i in range(len(units)):
        var unit = units[i].copy()
        var at = _unit_at(unit)
        var wants = _wants_at(unit)
        var target = "/packages/" + service + "/current/units/" + unit
        paths.add(at, _path_entry(service, "unit", target))
        paths.add(wants, _path_entry(service, "wants_link", at))
        if i < len(enabled):
            var links = _names(at, wants)
            var tos = _names(target, at)
            for k in range(2):
                var disk = rig.host_path(links[k])
                mkdir_p(parent_path(disk))
                symlink(tos[k], disk)
    return paths^


# Writes the entries of every `Paths` of `listed`, in the order of their paths, into `placed.json`.
def _seed_paths(rig: PlainRig, listed: List[_Paths]) raises:
    var keys = List[String]()
    var values = List[String]()
    for i in range(len(listed)):
        for j in range(len(listed[i].keys)):
            var at = len(keys)
            keys.append(listed[i].keys[j].copy())
            values.append(listed[i].values[j].copy())
            while at > 0 and keys[at - 1] > keys[at]:
                var key = keys[at - 1].copy()
                var value = values[at - 1].copy()
                keys[at - 1] = keys[at].copy()
                values[at - 1] = values[at].copy()
                keys[at] = key^
                values[at] = value^
                at -= 1
    var body = String()
    for i in range(len(keys)):
        if i > 0:
            body += ", "
        body += '"' + keys[i] + '": ' + values[i]
    var path = rig.placed_record_path()
    mkdir_p(parent_path(path))
    _ = unlink_if_there(path)
    write_private(path, ('{"schema": 1, "uninstalling": {}, "paths": {' + body + "}}").as_bytes())


# The starts of units the rig's service manager was asked for, in order.
def _starts(rig: PlainRig) -> List[String]:
    var out = List[String]()
    var events = rig.placed_log.log().events()
    for i in range(len(events)):
        if events[i].kind == Event.UNIT and events[i].call.kind == UnitCall.START:
            out.append(events[i].call.unit.copy())
    return out^


# Proves a host whose archive service, run as its own user, failed to start while its version was closed (`status=203/EXEC`;
# systemd gave up) and stays failed after the start opened the version has the units the archive enabled started again: the start
# starts each unit the archive enabled that is enabled still (`hello@a`, `hello@b`), and no unit whose `WantedBy=` link is gone
# (`hello@c`) or is not the archive's (`hello@d`, an operator's link elsewhere), none of hostkeeper's own archive version (its unit
# runs this daemon), none of an archive version that was not closed (`tierstore`, already 0555: nothing failed), and none of a
# service whose `current` names a published version and whose archive version, opened, is only kept (`moved`, which the move to
# its native package left as it was); the report lists the units started; and a second start, which opens nothing, starts nothing.
# Catches a start that leaves the units of a service whose version it opened down, or starts the units of any other.
def test_the_start_starts_again_the_enabled_units_of_an_archive_version_it_opened() raises:
    var rig = PlainRig.new("modes-units", NoHook())
    var guard = _Removable(rig.dir)
    var packages = rig.packages_dir.copy()
    _ = _left_closed(packages)
    _ = _archive(packages, "hostkeeper", "0.1.200", 0o700)
    _ = _archive(packages, "tierstore", "0.2.0", 0o555)
    _ = _published(packages, "moved", "2.0.0", 0o700)
    var kept = _archive(packages, "moved", "1.0.0", 0o700)
    for service in _names("hostkeeper", "tierstore", "moved"):
        chmod(join(packages, service), 0o700)
    var hello = _place_archive_units(
        rig, "hello", _names("hello@a.service", "hello@b.service"), _names("hello@c.service", "hello@d.service")
    )
    symlink("/elsewhere/hello@d.service", rig.host_path(_wants_at("hello@d.service")))
    var own = _place_archive_units(rig, "hostkeeper", _names("hostkeeper.service"), List[String]())
    var other = _place_archive_units(rig, "tierstore", _names("tierstore@a.service"), List[String]())
    var moved = _place_archive_units(rig, "moved", _names("moved.service"), List[String]())
    var every = List[_Paths]()
    every.append(hello^)
    every.append(own^)
    every.append(other^)
    every.append(moved^)
    _seed_paths(rig, every)

    var started = startup(rig.settings(), rig.ports(), own_version())

    var report = started.boot_report()
    _assert_names(report.package_dirs.opened, _names("hello", "hostkeeper"))
    assert_equal(_mode(kept), 0o555, "the kept archive version is opened too")
    var enabled = _names("hello@a.service", "hello@b.service")
    _assert_names(report.archive_units_started, enabled)
    _assert_names(_starts(rig), enabled)
    started^.end()

    rig.placed_log.log().clear()
    var again = startup(rig.settings(), rig.ports(), own_version())
    assert_equal(len(again.boot_report().archive_units_started), 0)
    assert_equal(len(_starts(rig)), 0)
    again^.end()
    _ = guard^


# The lines of `log` as one text.
def _said(log: List[String]) -> String:
    var out = String()
    for i in range(len(log)):
        if i > 0:
            out += "\n"
        out += log[i]
    return out^


# Proves an archive unit that cannot be started neither stops the start nor passes unsaid, and an unreadable `placed.json` starts
# nothing it cannot know is enabled: a start that fails for `hello@a` is an alert naming the service and the unit, and `hello@b` is
# started after it; with `placed.json` not JSON, the alert names the service and nothing of it is started. Catches an archive unit
# that cannot be started stopping the start, or passing unsaid, and an unreadable record starting what it cannot know.
def test_an_archive_unit_that_cannot_be_started_is_an_alert_and_the_start_goes_on() raises:
    var rig = PlainRig.new("modes-units-fail", NoHook())
    var guard = _Removable(rig.dir)
    _ = _left_closed(rig.packages_dir)
    var hello = _place_archive_units(rig, "hello", _names("hello@a.service", "hello@b.service"), List[String]())
    var every = List[_Paths]()
    every.append(hello^)
    _seed_paths(rig, every)
    rig.units.fail_start("hello@a.service")
    var pair = alerting(rig.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var report = BootReport()
    report.package_dirs = set_package_dirs(daemon.ctx)

    start_run_units(daemon.ctx, report)

    _assert_names(report.archive_units_started, _names("hello@b.service"))
    var said = _said(lines(log))
    assert_true("service=hello unit=hello@a.service: it could not be started" in said, said)

    _ = unlink_if_there(rig.placed_record_path())
    write_private(rig.placed_record_path(), String("not json").as_bytes())
    rig.placed_log.log().clear()
    var second = BootReport()
    second.package_dirs = PackageDirs(List[ModeSet](), _names("hello"))
    start_run_units(daemon.ctx, second)
    assert_equal(len(_starts(rig)), 0)
    var later = _said(lines(log))
    assert_true(
        "service=hello: the units its archive version enabled cannot be read, so none is started" in later,
        later,
    )
    _ = guard^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
