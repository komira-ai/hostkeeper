# =============================================================================
# test_archive_units_b.mojo -- the unit paths an archive version left, the failures: a repair that cannot run, a take-away, an
# install, a put-back and a forget that fail, and a service whose installer is not native.
# =============================================================================
#
# The port of the last six tests of crates/hostkeeper-daemon/tests/archive_units.rs (docs/design/packages-native.md, section
# 10.6), whose 485 lines are split in two (the first seven are in test_archive_units_a.mojo):
# a_repair_that_cannot_run_is_an_alert, a_take_away_that_fails_installs_nothing_and_is_tried_again,
# an_install_that_defers_puts_the_archives_links_back, a_put_back_that_fails_is_said_in_the_detail,
# a_forget_that_fails_switches_nothing_and_is_tried_again and
# the_repair_leaves_a_service_recorded_with_a_non_native_installer. Every test of the Rust file is ported, in
# test_archive_units_a.mojo or test_archive_units_b.mojo; none is left out.
#
# Changes from the Rust: the helpers the two files share are in testing_archive; the Rust closure that makes the package manager
# busy (`s.faults.busy.insert("install", 1000)`) is the fake's `set_busy`; the writes a filesystem fault counts are the
# `FaultFs`'s, as in the Rust, so the positions `writes - 3` and `writes - 6` are the Rust's. The rig's scratch directory is kept
# (`_ = nr^`) until the daemon's last use, which Mojo would otherwise end with the rig's last mention.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed.fakes import FakeUnitControl, FaultFs, Log
from hostkeeper_placed.store import InstalledEntry
from hostkeeper_steps._sys import write_private
from hostkeeper_steps.record import Activated

from hostkeeper_daemon.alerts import ALERT_START, alert_line
from hostkeeper_daemon.own_package_rules import OwnActivate
from hostkeeper_daemon.selfupdate_start import activate_own_package
from hostkeeper_daemon.testing_apt import APT_SERVICE
from hostkeeper_daemon.testing_archive import (
    HK_UNIT,
    HK_WANTS,
    activate_through,
    archive_target,
    deferred,
    expect_ended,
    failing,
    kind_at,
    link_at,
    link_of,
    moved_hostkeeper,
    native_web,
    reloads,
)
from hostkeeper_daemon.testing_assert import alerting, lines
from hostkeeper_daemon.testing_native import V2
from hostkeeper_daemon.testing_selfupdate import HK
from hostkeeper_daemon.unit_links import repair


# Proves a repair that cannot run is an alert, and the start goes on: a link that cannot be removed and a `placed.json` that
# cannot be read are each the alert `start_incomplete`, one line each, and the repair removes nothing. Catches a repair whose
# failure stops the start or passes unsaid.
def test_a_repair_that_cannot_run_is_an_alert() raises:
    var apt = native_web("units-repair-alerts")
    var dangling = "/units/web.service"
    link_at(apt.rig, archive_target(String(APT_SERVICE), "web.service"), dangling)

    var ports = apt.ports()
    ports.fs = FaultFs.failing_at(apt.rig.dir.path, 1, Log())
    ports.units = FakeUnitControl.new(Log())
    var armed = alerting(apt.rig.daemon_with(ports^))
    var daemon = armed[0].copy()
    var log = armed[1].copy()
    assert_equal(len(repair(daemon.ctx)), 0)
    var alerts = lines(log)
    assert_equal(len(alerts), 1, ", ".join(alerts))
    assert_true(
        alerts[0].startswith(
            alert_line(
                String(ALERT_START), "the dangling unit links were not all removed: cannot remove /units/web.service: "
            )
        ),
        ", ".join(alerts),
    )
    assert_true(apt.rig.there(dangling))

    write_private(apt.rig.placed_record_path(), String("not json").as_bytes())
    var armed_again = alerting(apt.daemon())
    var daemon_again = armed_again[0].copy()
    var log_again = armed_again[1].copy()
    assert_equal(len(repair(daemon_again.ctx)), 0)
    var alerts_again = lines(log_again)
    assert_true(
        len(alerts_again) == 1
        and alerts_again[0].startswith(
            alert_line(String(ALERT_START), "placed.json cannot be read, so no dangling unit link is removed: ")
        ),
        ", ".join(alerts_again),
    )
    assert_true(apt.rig.there(dangling))
    _ = apt^


# Proves a take-away that fails is not read as done and the install is not run after it: the `activate` is tried again
# (`io_error`, naming the archive's paths), apt installs nothing, and the link is still there. Catches a take-away that fails read
# as done, or the install run after it.
def test_a_take_away_that_fails_installs_nothing_and_is_tried_again() raises:
    var nr = moved_hostkeeper("units-take-away-fails")
    var from_ = nr.calls()

    var ended = activate_through(nr, failing(nr, 1))
    var why = deferred(ended[0])

    assert_equal(why[0], "io_error")
    assert_true(
        why[1].startswith("the paths of the archive version: cannot remove /units/hostkeeper.service: "), why[1]
    )
    for label in nr.labels_since(from_):
        assert_true(label != "apt-get install", label)
    assert_true(nr.rig.there(HK_UNIT))
    _ = nr^


# Proves an install that defers puts the archive's links back: the archive's unit link and `WantedBy=` link are as they were, and
# `placed.json` still lists them for the next try. Catches an install that defers after the take-away leaving the service with no
# unit systemd knows.
def test_an_install_that_defers_puts_the_archives_links_back() raises:
    var nr = moved_hostkeeper("units-install-defers")
    nr.host.set_busy("install", 1000)

    var daemon = nr.daemon_at(V2)
    var why = deferred(activate_own_package(daemon.ctx))

    assert_equal(why[0], "package_manager_busy")
    assert_equal(link_of(nr.rig, HK_UNIT), Optional[String](archive_target(HK, "hostkeeper.service")))
    assert_equal(link_of(nr.rig, HK_WANTS), Optional[String](HK_UNIT))
    assert_equal(kind_at(nr.rig, HK_UNIT), '"unit"')
    _ = nr^


# Proves a put-back that fails is said in the detail: the installer's reason stays, and its detail says the links were not put
# back. Catches a put-back that fails passed over.
def test_a_put_back_that_fails_is_said_in_the_detail() raises:
    var twin = moved_hostkeeper("units-put-back-twin")
    twin.host.set_busy("install", 1000)
    var counted = activate_through(twin, failing(twin, UInt64.MAX))
    var writes = counted[1]
    var nr = moved_hostkeeper("units-put-back-fails")
    nr.host.set_busy("install", 1000)

    # The put-back writes a link and syncs its directory for each of the two links: its first write is the fourth from the end.
    var ended = activate_through(nr, failing(nr, writes - 3))
    var why = deferred(ended[0])

    assert_equal(why[0], "package_manager_busy")
    assert_true(
        "; the archive's links were not put back: cannot link /units/hostkeeper.service: " in why[1], why[1]
    )
    _ = twin^
    _ = nr^


# Proves a forget that fails is not read as done and `current` is not switched after it: the `activate` is tried again
# (`io_error`, naming the archive's paths), and `current` does not name the new version. Catches a forget that fails read as done,
# or `current` switched after it.
def test_a_forget_that_fails_switches_nothing_and_is_tried_again() raises:
    var twin = moved_hostkeeper("units-forget-twin")
    var counted = activate_through(twin, failing(twin, UInt64.MAX))
    expect_ended(counted[0], OwnActivate.ended(Activated.succeeded(Optional[String]())))
    var writes = counted[1]
    var nr = moved_hostkeeper("units-forget-fails")

    # After the forget (a write, its sync, a rename and the directory's sync), the switch of `current` writes a link, renames it
    # and syncs its directory: the forget's first write is the seventh from the end.
    var ended = activate_through(nr, failing(nr, writes - 6))
    var why = deferred(ended[0])

    assert_equal(why[0], "io_error")
    assert_true(why[1].startswith("the paths of the archive version: cannot write "), why[1])
    assert_true(nr.linked("current") != Optional[String](V2))
    _ = twin^
    _ = nr^


# Proves the start's repair does not reach a service whose installer is not native: a dangling link into the package directory of
# a service recorded with the archive installer stays, and nothing reloads. Catches the start's repair reaching a service whose
# installer is not native.
def test_the_repair_leaves_a_service_recorded_with_a_non_native_installer() raises:
    var apt = native_web("units-non-native")
    var record = apt.rig.placed_record()
    record.put_installed("other", InstalledEntry("hostkeeper-archive"))
    apt.rig.save_placed(record)
    var dangling = "/units/other.service"
    link_at(apt.rig, archive_target("other", "other.service"), dangling)
    apt.rig.placed_log.log().clear()

    var daemon = apt.daemon()
    assert_equal(len(repair(daemon.ctx)), 0)

    assert_true(apt.rig.there(dangling))
    assert_equal(reloads(apt.rig), 0)
    _ = apt^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
