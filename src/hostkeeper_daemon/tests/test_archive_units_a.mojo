# =============================================================================
# test_archive_units_a.mojo -- the unit paths an archive version left: the `activate` of hostkeeper's own package takes them away
# and checks that systemd loads the package's unit, a service's native install does the same, and the start removes a dangling
# unit link an earlier move left.
# =============================================================================
#
# The port of the first seven tests of crates/hostkeeper-daemon/tests/archive_units.rs (docs/design/packages-native.md, section
# 10.6), whose 485 lines are split in two (the last six are in test_archive_units_b.mojo):
# hostkeepers_move_takes_away_the_archives_unit_link_and_its_unit_loads_from_the_package,
# a_unit_systemd_does_not_load_from_the_package_fails_the_activate_and_keeps_the_paths,
# a_service_installed_over_its_archive_paths_has_them_taken_away, an_install_with_no_archive_paths_asks_systemd_nothing,
# the_start_removes_a_dangling_unit_link_of_a_native_service_and_leaves_the_rest,
# the_repair_says_what_it_removed_in_one_line_and_a_repeat_does_nothing and
# a_host_with_no_native_service_repairs_nothing. Every test of the Rust file is ported, in test_archive_units_a.mojo or
# test_archive_units_b.mojo; none is left out.
#
# Changes from the Rust: the helpers the two files share (the archive's `paths` in `placed.json`, links in the rig's unit
# directory, the host that moved hostkeeper) are in testing_archive; the `paths` are read as JSON text; `the_start_removes_...`
# reads the unit directory as the rig names it (`/units`). The rig's scratch directory is kept (`_ = apt^`) until the daemon's
# last use, which Mojo would otherwise end with the rig's last mention.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class
from hostkeeper_install.fakes_apt import Answer, out
from hostkeeper_steps.record import Activated

from hostkeeper_daemon.own_package_rules import OwnActivate
from hostkeeper_daemon.selfupdate_start import activate_own_package
from hostkeeper_daemon.start import startup
from hostkeeper_daemon.testing_apt import APT_SERVICE, StdApt, package
from hostkeeper_daemon.testing_archive import (
    HK_UNIT,
    HK_WANTS,
    archive_target,
    entry,
    expect_ended,
    kind_at,
    link_at,
    moved_hostkeeper,
    native_web,
    paths_absent,
    paths_text,
    reloads,
    seed_path,
    web_install,
)
from hostkeeper_daemon.testing_assert import alerting, lines, succeeded
from hostkeeper_daemon.testing_native import V2
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.unit_links import repair


# Proves the `activate` hostkeeper's new binary owes after the move takes the archive's unit link and `WantedBy=` link away,
# reloads systemd, installs the package, asks systemd for hostkeeper's unit once after the install, and drops the paths from
# `placed.json`. Catches the move of hostkeeper leaving its archive's unit link in the unit directory (the link dangles and hides
# the `.deb`'s unit: systemd finds none, the unit never loads, and the daemon reports its own service absent).
def test_hostkeepers_move_takes_away_the_archives_unit_link_and_its_unit_loads_from_the_package() raises:
    var nr = moved_hostkeeper("units-own-move")
    nr.rig.placed_log.log().clear()
    var from_ = nr.calls()

    var daemon = nr.daemon_at(V2)
    expect_ended(activate_own_package(daemon.ctx), OwnActivate.ended(Activated.succeeded(Optional[String]())))

    assert_false(nr.rig.there(HK_UNIT))
    assert_false(nr.rig.there(HK_WANTS))
    assert_equal(paths_text(nr.rig), "{}")
    assert_equal(nr.linked("current"), Optional[String](V2))
    var labels = nr.labels_since(from_)
    var install = -1
    var show = -1
    for i in range(len(labels)):
        if labels[i] == "apt-get install" and install < 0:
            install = i
        if labels[i] == "systemctl show" and show < 0:
            show = i
    assert_true(install >= 0 and show >= 0 and install < show, ", ".join(labels))
    var shown = nr.host.calls_of("systemctl show")
    assert_equal(len(shown), 1)
    assert_equal(shown[0].run.args[len(shown[0].run.args) - 1], "hostkeeper.service")
    assert_equal(reloads(nr.rig), 1, "the take-away's reload")
    _ = nr^


# Proves an `activate` whose package's unit systemd does not load from the package ends `Failed`, of class environment,
# `unit_not_loaded`; `current` is not switched, and `placed.json` keeps the archive's paths, so the next `activate` checks again.
# Catches an `activate` that ends `Succeeded` while systemd still does not load the package's unit.
def test_a_unit_systemd_does_not_load_from_the_package_fails_the_activate_and_keeps_the_paths() raises:
    var nr = moved_hostkeeper("units-own-hidden")
    nr.host.answer(
        "systemctl show",
        0,
        Answer.output(
            out(0, "LoadState=loaded\nFragmentPath=/run/systemd/transient/hostkeeper.service\n", "")
        ),
    )

    var daemon = nr.daemon_at(V2)
    expect_ended(
        activate_own_package(daemon.ctx),
        OwnActivate.ended(Activated.failed(Class.ENVIRONMENT, "unit_not_loaded")),
    )

    assert_true(nr.linked("current") != Optional[String](V2))
    assert_equal(kind_at(nr.rig, HK_UNIT), '"unit"')
    assert_false(nr.rig.there(HK_UNIT))
    _ = nr^


# Proves a service's native install over its archive paths (the move of a service through the switch, not hostkeeper's own)
# takes the unit link away, asks systemd about the unit once, and drops the path from the record. Catches a native install
# over an archive leaving the archive's unit link.
def test_a_service_installed_over_its_archive_paths_has_them_taken_away() raises:
    var apt = StdApt.new("units-service-move")
    var unit = "/units/web.service"
    var target = archive_target(String(APT_SERVICE), "web.service")
    seed_path(apt.rig, unit, entry(String(APT_SERVICE), "unit", target))
    link_at(apt.rig, target, unit)
    var pin = apt.publish(package("2.0.0"))

    var daemon = apt.daemon()
    assert_equal(daemon.order(web_install("2.0.0", "2.0.0", pin, 1)), succeeded())

    assert_false(apt.rig.there(unit))
    assert_equal(paths_text(apt.rig), "{}")
    assert_equal(len(apt.host.calls_of("systemctl show")), 1)
    _ = apt^


# Proves an install with no archive paths asks systemd nothing about its units, and the record is not given a `paths` key.
# Catches an install with no archive paths asking systemd about its units.
def test_an_install_with_no_archive_paths_asks_systemd_nothing() raises:
    var apt = StdApt.new("units-no-paths")
    var pin = apt.publish(package("2.0.0"))

    var daemon = apt.daemon()
    assert_equal(daemon.order(web_install("2.0.0", "2.0.0", pin, 1)), succeeded())

    assert_equal(len(apt.host.calls_of("systemctl show")), 0)
    assert_true(paths_absent(apt.rig))
    _ = apt^


# Proves the start removes the dangling link into a native service's package directory before the boot pass, reloads systemd and
# records it in the report, while a link an operator placed that points elsewhere, a link into the package directory of a service
# with no native installer, and a link whose target is there stay as they are. Catches a host an earlier release moved staying
# broken across restarts.
def test_the_start_removes_a_dangling_unit_link_of_a_native_service_and_leaves_the_rest() raises:
    var apt = native_web("units-start-repair")
    ref rig = apt.rig
    var dangling = "/units/web.service"
    var operator = "/units/custom.service"
    var other = "/units/other.service"
    var resolving = "/units/web-tools.service"
    link_at(rig, archive_target(String(APT_SERVICE), "web.service"), dangling)
    link_at(rig, "/opt/units/custom.service", operator)
    link_at(rig, archive_target("other", "other.service"), other)
    var program = "/packages/" + String(APT_SERVICE) + "/current/tree/usr/bin/web"
    assert_true(rig.there(program), "the native tree has the program")
    link_at(rig, program, resolving)
    rig.placed_log.log().clear()

    var started = startup(rig.settings(), apt.ports(), own_version())

    var report = started.boot_report()
    var want: List[String] = [dangling]
    assert_equal(report.unit_links, want)
    assert_false(rig.there(dangling))
    var kept: List[String] = [operator, other, resolving]
    for each in kept:
        assert_true(rig.there(each), each)
    assert_equal(reloads(rig), 1)
    started^.end()
    _ = apt^


# Proves the repair says what it removed in one log line, and that a second start removes and logs nothing. Catches the repair's
# one log line missing or saying something else, and a second start removing or logging anything.
def test_the_repair_says_what_it_removed_in_one_line_and_a_repeat_does_nothing() raises:
    var apt = native_web("units-repair-log")
    link_at(apt.rig, archive_target(String(APT_SERVICE), "web.service"), "/units/web.service")
    var armed = alerting(apt.daemon())
    var daemon = armed[0].copy()
    var log = armed[1].copy()

    var removed: List[String] = ["/units/web.service"]
    assert_equal(repair(daemon.ctx), removed)
    var said: List[String] = [
        "hostkeeper daemon: level=info removed the dangling unit links an earlier move left, then reloaded the service manager:"
        " /units/web.service"
    ]
    assert_equal(lines(log), said)

    assert_equal(len(repair(daemon.ctx)), 0)
    assert_equal(len(lines(log)), 1)
    _ = apt^


# Proves a host that runs no service natively repairs nothing: with no native installer recorded, the unit directory is not read,
# the dangling link stays and nothing is logged. Catches a dangling link removed for a host that runs no service natively.
def test_a_host_with_no_native_service_repairs_nothing() raises:
    var apt = StdApt.new("units-no-native")
    var dangling = "/units/web.service"
    link_at(apt.rig, archive_target(String(APT_SERVICE), "web.service"), dangling)
    var armed = alerting(apt.daemon())
    var daemon = armed[0].copy()
    var log = armed[1].copy()

    assert_equal(len(repair(daemon.ctx)), 0)

    assert_true(apt.rig.there(dangling))
    assert_equal(len(lines(log)), 0)
    _ = apt^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
