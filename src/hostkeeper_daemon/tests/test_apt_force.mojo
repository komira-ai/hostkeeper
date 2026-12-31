# =============================================================================
# test_apt_force.mojo -- the hookless `force` of an `apt` service (design section 5.6, packages-repositories.md section 4): the
# version is staged, or found sealed, by the repository installer, step 11 activates it through the installer and switches
# `current`, and the links a package would place are neither made nor removed.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/apt_force.rs, all three of its tests:
# a_force_to_the_previous_apt_version_installs_it_from_its_sealed_copy,
# a_force_whose_stage_fails_is_failed_before_commit_and_changes_nothing and
# a_force_that_repairs_drift_leaves_no_reason_for_the_next_update. None is left out.
#
# Every test runs on the apt host of the harness (`StdApt`); the order builders, `failed_before` and `rig_calls` (the calls of a
# force in the placed log) are testing_apt_b's, `unit_calls` gives the calls as `stop <unit>` and `start <unit>`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_apt import APT_SERVICE, StdApt, UNIT, apt_entry, held, labels_since, linked, package, recorded, unit_calls
from hostkeeper_daemon.testing_apt_b import exists, failed_before, force_of, install_of, rig_calls, same_inst, update_of
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon.testing_orders import force_order, with_entry
from hostkeeper_hook import Class, VerdictKind


def _has(items: List[String], item: String) -> Bool:
    for i in range(len(items)):
        if items[i] == item:
            return True
    return False


# Proves a `force` of an apt service to its kept previous version downgrades from the sealed copy: nothing is fetched from the
# repository, the installer's `activate` installs the older package and holds it, `current` and `previous` swap, the unit is
# stopped and started again, no link is made or removed, and the verdict is `Succeeded`. Catches a force that fetches the package
# again, switches `current` without installing the package, or links the files of a package the package manager owns.
def test_a_force_to_the_previous_apt_version_installs_it_from_its_sealed_copy() raises:
    var apt = StdApt.new("apt-force-previous")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    var two = apt.publish(package("2.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    assert_equal(daemon.order(update_of("2.0.0", "2.0.0-1", two, 2)), succeeded())
    apt.host.empty_repositories()
    apt.rig.placed_log.log().clear()
    var calls = len(apt.host.calls())
    assert_equal(daemon.order(force_of("1.0.0", "1.0.0-1", one, 3, 0)), succeeded())
    var tools = labels_since(apt, calls)
    assert_false(_has(tools, "apt-get update") or _has(tools, "apt-get download"), "nothing was fetched: " + String(len(tools)))
    assert_true(_has(tools, "apt-get install"), String(len(tools)))
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("1.0.0-1")))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))
    assert_equal(linked(apt, "previous"), Optional[String]("2.0.0"))
    var entry = recorded(daemon)
    assert_true(Bool(entry) and entry.value().version == Optional[String]("1.0.0-1"))
    var units = unit_calls(apt)
    assert_true(len(units) > 0)
    assert_equal(units[0], "stop " + UNIT)
    assert_equal(units[len(units) - 1], "start " + UNIT)
    var placed = rig_calls(apt)
    for i in range(len(placed)):
        assert_false(placed[i].startswith("link ") or placed[i].startswith("unlink "), "no link was made or removed: " + placed[i])


# Proves a `force` of an apt service to a version that cannot be staged ends before the commit point with the stage's own verdict
# and changes nothing: a version the index does not list is `Deferred`, `not_in_repository`; an entry naming a repository the host
# does not configure is `Failed` before the commit, `environment`, `repository_unknown`; no package is installed, and the
# installed package, `current` and the version directories stay. Catches a force whose stage fails that is refused, or that goes
# on to switch `current` to a version that is not installed.
def test_a_force_whose_stage_fails_is_failed_before_commit_and_changes_nothing() raises:
    var apt = StdApt.new("apt-force-stage-fails")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    var calls = len(apt.host.calls())
    var reply = daemon.order(force_of("1.1.0", "1.1.0-1", one, 2, 0))
    assert_true(reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.DEFERRED, "not deferred: " + String(reply))
    assert_true(Bool(reply.reason) and reply.reason.value() == "not_in_repository", String(reply))
    var elsewhere = apt_entry("1.0.0-1", one)
    elsewhere.repository = Optional[String]("elsewhere")
    var unknown = with_entry(force_order(APT_SERVICE, "1.2.0", one, 3, 0), elsewhere)
    assert_equal(daemon.order(unknown), failed_before(Class.ENVIRONMENT, "repository_unknown"))
    var tools = labels_since(apt, calls)
    assert_false(_has(tools, "apt-get install"), String(len(tools)))
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("1.0.0-1")))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))
    assert_false(exists(apt.version_dir("1.1.0")))


# Proves a force that installs over drift leaves no `drift_repaired` behind for a later order: a package moved by hand is put back
# by a force, and the next update, which finds the package where its record says, ends `Succeeded` with no reason. Catches a drift
# that a force repaired being reported by the next update, which repaired nothing.
def test_a_force_that_repairs_drift_leaves_no_reason_for_the_next_update() raises:
    var apt = StdApt.new("apt-force-drift")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    var two = apt.publish(package("2.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    apt.host.set_installed(APT_SERVICE, "0.9.0-1", "i", False)
    assert_equal(daemon.order(force_of("1.0.0", "1.0.0-1", one, 2, 0)), succeeded())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("1.0.0-1")))
    assert_equal(daemon.order(update_of("2.0.0", "2.0.0-1", two, 3)), succeeded())
    _ = apt^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
