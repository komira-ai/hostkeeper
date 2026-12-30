# =============================================================================
# test_verbs_force_switch_faults.mojo -- the parts of a force's switch that meet a fault: a version left whose manifest cannot be
# read, a target whose tree is not on the host, and an installer whose `activate` fails.
# =============================================================================
#
# The Rust has no test of these three paths of crates/hostkeeper-daemon/src/verbs/force/switch.rs apart from the whole force; these
# tests ask `stop_left`, `left_run`, `parts` and `run` of the Mojo port and assert what they say, raise and leave on the host.
#
# Not ported: none (no Rust test is left out). Deviations from the Rust: `Stop` is raised, so a test catches it and reads its
# `kind`, `failure` and `why`; the log is read through the harness's `alerting`.
# =============================================================================

from hostkeeper_config.names import Version
from hostkeeper_config.manifest import Expected
from hostkeeper_config.platform import Platform
from hostkeeper_hook import Class
from hostkeeper_steps._sys import IoError
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.target_manifest import manifest as manifest_of
from hostkeeper_daemon.testing_apt import APT_SERVICE, StdApt, held, linked, package
from hostkeeper_daemon.testing_apt_b import failed_before, force_of, install_of, same_inst, update_of
from hostkeeper_daemon.testing_assert import alerting, lines, name, succeeded
from hostkeeper_daemon.testing_force import UNIT, WEB, link_of
from hostkeeper_daemon.testing_host import StdHost, runs
from hostkeeper_daemon.verbs_force_switch import Failure, Stop, left_run, parts, stop_left
from hostkeeper_daemon.verbs_force_target import ForceTarget


def _list(*items: String) -> List[String]:
    """The given texts as one list."""
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


# `left_run` of `version` of web, and the text it raised: the empty text when it raised nothing.
def _why_unread[
    P: DaemonPorts
](ctx: Ctx[P], version: String) -> String:
    try:
        _ = left_run(ctx, name(WEB), version)
    except why:
        return why
    return String()


# Proves a version left that is not on the host is no reason to stop the force: `stop_left` logs that its manifest cannot be read
# (the refusal's text in the parentheses) and that only the target's active run units are stopped, and raises nothing; `left_run`
# raises that same text. Catches a force that fails, or is silent, over a version left whose manifest is gone.
def test_a_version_left_whose_manifest_is_gone_is_logged_and_the_force_goes_on() raises:
    var host = StdHost.new("force-switch-left-gone")
    host.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", _list(UNIT)))
    host.forced(host.daemon(), "1.0.0", 1)
    var pair = alerting(host.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var why = _why_unread(daemon.ctx, "9.9.9")
    assert_true(why.byte_length() > 0, "left_run raised nothing for a version that is not on the host")
    stop_left(daemon.ctx, name(WEB), Optional[String]("9.9.9"), List[String]())
    assert_equal(
        lines(log),
        _list(
            "hostkeeper daemon: force of web: the manifest of 9.9.9 cannot be read ("
            + why
            + "); only the target's active run units are stopped"
        ),
    )
    assert_true(host.rig.dir.path.byte_length() > 0, "the host outlives the daemon: its scratch directory goes with its last use")


# Proves a version left whose name is not a version is read as no manifest at all: `left_run` raises the text of the version's
# parse error and `stop_left` logs it in place of a refusal's text, and stops nothing. Catches a version name that is joined to a
# path unparsed.
def test_a_version_left_that_is_no_version_name_is_logged_and_the_force_goes_on() raises:
    var host = StdHost.new("force-switch-left-bad-name")
    host.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", _list(UNIT)))
    host.forced(host.daemon(), "1.0.0", 1)
    var pair = alerting(host.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var expected = String()
    try:
        _ = Version.parse("not/a/version")
    except bad:
        expected = String(bad)
    assert_true(expected.byte_length() > 0, "the parse of a bad version raised nothing")
    assert_equal(_why_unread(daemon.ctx, "not/a/version"), expected)
    stop_left(daemon.ctx, name(WEB), Optional[String]("not/a/version"), List[String]())
    assert_equal(
        lines(log),
        _list(
            "hostkeeper daemon: force of web: the manifest of not/a/version cannot be read ("
            + expected
            + "); only the target's active run units are stopped"
        ),
    )
    assert_true(link_of(host, WEB, "current") == Optional[String]("1.0.0"), "current is where the force left it")


# Proves a target whose version directory is not on the host fails the switch before it changes anything: `parts` raises
# `Stop.FAILED` with the failure kind `LINK` and the text of the missing directory, and `current` still names the version it named. Catches
# a switch that goes on to the installer's `activate` for a tree the seal does not describe.
def test_a_target_whose_tree_is_not_on_the_host_fails_link_failed_before_the_switch() raises:
    var host = StdHost.new("force-switch-no-tree")
    host.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", _list(UNIT)))
    host.forced(host.daemon(), "1.0.0", 1)
    var daemon = host.daemon()
    var service = name(WEB)
    var left_dir = daemon.ctx.dirs.packages + "/" + WEB + "/1.0.0"
    var expected = Expected(service.copy(), Version.parse("1.0.0"), Platform.current())
    var manifest = manifest_of(left_dir, expected, daemon.ctx.own_version)
    manifest.version = Version.parse("2.0.0")
    var target = ForceTarget(manifest^, host.entry(WEB, "1.0.0"), String())
    var rec = host.record(WEB)
    var force = rec.force.value().copy()
    var store = daemon.ctx.store(service)
    var stopped = False
    try:
        parts(daemon.ctx, store, rec, force, target)
    except stop:
        stopped = True
        assert_equal(stop.kind, Stop.FAILED)
        assert_equal(stop.failure, Failure.LINK)
        assert_equal(stop.why, String(IoError.os(2)))
    assert_true(stopped, "parts went on past a tree that is not on the host")
    assert_equal(link_of(host, WEB, "current"), Optional[String]("1.0.0"))


# Proves a force whose installer cannot activate the version (the package manager's lock is held for as long as the installer
# waits) ends `Failed` before the commit, blamed on the environment, `link_failed`, with one `force_failed` alert naming the
# service and the token; `current` still names the version it named and the installed package is the old one. Catches a force
# that switches `current` to a version whose package was not installed, or reports the installer's failure as a success.
def test_a_force_whose_installer_cannot_activate_fails_link_failed_before_the_commit() raises:
    var apt = StdApt.new("force-switch-activate-busy")
    var pair = alerting(apt.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var one = apt.publish(package("1.0.0-1"))
    var two = apt.publish(package("2.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    assert_equal(daemon.order(update_of("2.0.0", "2.0.0-1", two, 2)), succeeded())
    apt.host.set_busy("install", 1000)
    assert_equal(daemon.order(force_of("1.0.0", "1.0.0-1", one, 3, 0)), failed_before(Class.ENVIRONMENT, "link_failed"))
    assert_equal(linked(apt, "current"), Optional[String]("2.0.0"))
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("2.0.0-1")), "the installed package is the old one")
    var alerts = List[String]()
    var logged = lines(log)
    for i in range(len(logged)):
        if "alert=force_failed" in logged[i]:
            alerts.append(logged[i])
    assert_equal(len(alerts), 1)
    assert_true("service=web: link_failed: " in alerts[0], alerts[0])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
