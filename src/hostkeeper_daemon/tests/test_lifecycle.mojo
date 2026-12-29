# =============================================================================
# test_lifecycle.mojo -- where a service is in its life on the host (design section 6.1): the lifecycle the daemon reports, the
# orders it refuses for it, and what a `placed.json` it cannot read does to each.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/lifecycle.rs, all 6 of its tests:
# the_lifecycle_rules_refuse_by_where_the_service_is, each_failure_of_linking_has_its_token,
# force_is_refused_while_a_service_is_tombstoned, status_reports_removing_while_an_uninstall_is_unfinished,
# a_placed_json_that_cannot_be_read_holds_every_change and a_tombstone_whose_release_cannot_run_the_hook_is_interrupted.
# None is left out. The host is the harness's `StdHost` (a `NativeHost` of the apt rig); `placed.json` is read and written
# through the rig, and a file of the host is reached through `host_path`, which puts the host's root under the rig's scratch
# directory.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict, VerdictKind
from hostkeeper_placed._sys import IoError
from hostkeeper_placed.error import Owner, PlacedError
from hostkeeper_placed.store import Tombstone

from hostkeeper_daemon.boot import boot_pass
from hostkeeper_daemon.boot_types import Outcome
from hostkeeper_daemon.checks import force_allowed, installed_rule
from hostkeeper_daemon.installed import Lifecycle
from hostkeeper_daemon.order_types import HookedVerb
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import alerting, lines, name, snapshot
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_orders import uninstall_order
from hostkeeper_daemon.testing_threads import spawn_order
from hostkeeper_steps._sys import join, lstat, mkdir_p, unlink, write_private


def _exists(path: String) raises -> Bool:
    """A file, a link or a directory is at `path`."""
    if lstat(path):
        return True
    return False


def _assert_strings(got: List[String], want: List[String], what: String) raises:
    """`got` is exactly `want`, in order."""
    assert_equal(len(got), len(want), what + ": the count")
    for i in range(len(got)):
        assert_equal(got[i], want[i], what + ": entry " + String(i))


def _failed(reply: Reply) -> Bool:
    """`reply` is a finished order whose verdict is `Failed`."""
    return reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.FAILED


def _succeeded(reply: Reply) -> Bool:
    """`reply` is a finished order whose verdict is `Succeeded`."""
    return reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.SUCCEEDED


def _installed(farm: StdHost, daemon: TestDaemon, service: String) raises:
    """`service` installed at 1.0.0 from a package that runs a unit, with an `uninstall` bound, and 2.0.0 of it published to
    force."""
    _ = farm.publish_placed(service, "1.0.0", Optional[UInt64](300))
    _ = farm.publish_placed(service, "2.0.0", Optional[UInt64](300))
    var reply = daemon.order(farm.install(service, "1.0.0", 1))
    assert_true(_succeeded(reply), String(reply))


def _assert_link_failed(reply: Reply) raises:
    """`reply` is a refusal `link_failed`."""
    assert_true(reply.refusal() == Optional[Refusal](Refusal.LINK_FAILED), String(reply))


def _rule(verb: HookedVerb, installed: Bool, resuming: Bool, tombstoned: Bool) -> Optional[Refusal]:
    """What `installed_rule` refuses with, none when it accepts."""
    try:
        installed_rule(verb, installed, resuming, tombstoned)
    except e:
        return Optional[Refusal](e.copy())
    return None


def _force_rule(lifecycle: Lifecycle) -> Optional[Refusal]:
    """What `force_allowed` refuses with, none when it accepts."""
    try:
        force_allowed(lifecycle)
    except e:
        return Optional[Refusal](e.copy())
    return None


struct _Row(Copyable, Movable):
    """A row of the table of `installed_rule`."""

    var verb: HookedVerb
    var installed: Bool
    var resuming: Bool
    var tombstoned: Bool
    var want: Optional[Refusal]

    def __init__(out self, verb: HookedVerb, installed: Bool, resuming: Bool, tombstoned: Bool, want: Optional[Refusal]):
        self.verb = verb
        self.installed = installed
        self.resuming = resuming
        self.tombstoned = tombstoned
        self.want = want


# Proves a tombstone refuses every hooked order; `install` needs no release installed and the others one; a resumed order passes
# whatever `current` says; `force` is refused while an install or an uninstall is under way; and `Lifecycle.of` names where a
# service is from its tombstone, its release and its work. Catches the lifecycle rules applied to the wrong verb or the wrong
# state.
def test_the_lifecycle_rules_refuse_by_where_the_service_is() raises:
    var rows = List[_Row]()
    rows.append(_Row(HookedVerb.INSTALL, False, False, False, None))
    rows.append(_Row(HookedVerb.INSTALL, True, False, False, Optional[Refusal](Refusal.ALREADY_INSTALLED)))
    rows.append(_Row(HookedVerb.INSTALL, True, True, False, None))
    rows.append(_Row(HookedVerb.UPDATE, True, False, False, None))
    rows.append(_Row(HookedVerb.UPDATE, False, False, False, Optional[Refusal](Refusal.NOT_INSTALLED)))
    rows.append(_Row(HookedVerb.FORCE_ROLLBACK, False, False, False, Optional[Refusal](Refusal.NOT_INSTALLED)))
    rows.append(_Row(HookedVerb.UPDATE, False, True, False, None))
    rows.append(_Row(HookedVerb.UPDATE, True, False, True, Optional[Refusal](Refusal.UNINSTALLING)))
    rows.append(_Row(HookedVerb.INSTALL, False, True, True, Optional[Refusal](Refusal.UNINSTALLING)))
    for row in rows:
        var what = String(
            row.verb.name(), " installed=", row.installed, " resuming=", row.resuming, " tombstoned=", row.tombstoned
        )
        assert_true(_rule(row.verb, row.installed, row.resuming, row.tombstoned) == row.want, what)

    assert_false(Bool(_force_rule(Lifecycle.RUNNING)), "force of a running service")
    assert_false(Bool(_force_rule(Lifecycle.ABSENT)), "force of an absent service")
    assert_true(
        _force_rule(Lifecycle.INSTALLING) == Optional[Refusal](Refusal.INSTALLING), "force of a service being installed"
    )
    assert_true(
        _force_rule(Lifecycle.REMOVING) == Optional[Refusal](Refusal.UNINSTALLING), "force of a service being removed"
    )

    assert_true(Lifecycle.of(True, True, True) == Lifecycle.REMOVING, "tombstoned, installed, busy")
    assert_true(Lifecycle.of(True, False, False) == Lifecycle.REMOVING, "tombstoned only")
    assert_true(Lifecycle.of(False, True, True) == Lifecycle.RUNNING, "installed and busy")
    assert_true(Lifecycle.of(False, False, True) == Lifecycle.INSTALLING, "busy only")
    assert_true(Lifecycle.of(False, False, False) == Lifecycle.ABSENT, "nothing")


# Proves a `current` or `previous` that is no link to a version is `path_conflict`, and a failure of the host `link_failed`.
# Catches a failure of the links reported with another token.
def test_each_failure_of_linking_has_its_token() raises:
    var conflict = PlacedError.path_conflict("/etc/x", Owner.file())
    assert_true(Refusal.of_placed(conflict) == Refusal.PATH_CONFLICT, String(conflict))
    var io = PlacedError.io("write", "/var/lib/hostkeeper/placed.json", IoError.other("full"))
    assert_true(Refusal.of_placed(io) == Refusal.LINK_FAILED, String(io))


# Proves a force of a tombstoned service is `uninstalling`, and of one whose first install is under way `installing`, each with
# nothing on disk changed, and that the refusal of the force of `web` says `force of web: it is Removing`. Catches a force that
# cuts into an install or an uninstall, or changes anything while it is refused.
def test_force_is_refused_while_a_service_is_tombstoned() raises:
    var farm = StdHost.new("force-refused")
    var daemon = farm.daemon()
    _installed(farm, daemon, "web")
    farm.launcher.additive_exits("web", Step.UNINSTALL, 1)
    var failed = daemon.order(uninstall_order("web", 1))
    assert_true(_failed(failed), String(failed))
    var versions = List[String]()
    versions.append("1.0.0")
    versions.append("2.0.0")
    for version in versions:
        _ = farm.publish_placed("new", version, None)
    var gate = farm.launcher.hold("new", Step.PREPARE)
    var installing = spawn_order(daemon, farm.install("new", "1.0.0", 1))
    gate.entered(installing)
    var before = snapshot(farm.rig.dir.path)
    var services = List[String]()
    services.append("web")
    services.append("new")
    var refusals = List[Refusal]()
    refusals.append(Refusal.UNINSTALLING)
    refusals.append(Refusal.INSTALLING)
    for i in range(len(services)):
        var reply = daemon.order(farm.force(services[i], "2.0.0", 1, 1))
        assert_true(reply.refusal() == Optional[Refusal](refusals[i]), services[i] + ": " + String(reply))
    var refused = daemon.order(farm.force("web", "2.0.0", 1, 1))
    assert_true(refused.kind == Reply.REFUSED, String(refused))
    assert_equal(refused.detail, "force of web: it is Removing")
    _assert_strings(snapshot(farm.rig.dir.path), before, "the host's files")
    gate.release()
    assert_true(installing.result().kind == Reply.FINISHED, "the install ends")
    # The host's scratch directory is used to the end, so that it is not removed while the install still runs.
    assert_true(_exists(farm.rig.dir.path), "the host's files stay")


# Proves a service whose uninstall failed is `removing`, with the uninstall's verdict, its step and its try as `last`, in the
# library's report; a tombstone with nothing else of its service left is listed and `removing`; a service that runs a release is
# `running`, one being installed `installing`, one with only a staged version `absent`; and once the uninstall is done the
# service is no longer listed. Catches an uninstall that is not reported while it is unfinished, or reported with the wrong
# verdict.
def test_status_reports_removing_while_an_uninstall_is_unfinished() raises:
    var farm = StdHost.new("status-removing")
    var daemon = farm.daemon()
    _installed(farm, daemon, "web")
    farm.launcher.additive_line("web", Step.UNINSTALL, 1, '{"class":"environment","reason":"drain"}')
    var failed = daemon.order(uninstall_order("web", 7))
    assert_true(_failed(failed), String(failed))
    farm.rig.running("api", "1.0.0")
    farm.rig.stage("db", "1.0.0")
    var record = farm.rig.placed_record()
    record.put_tombstone("ghost", Tombstone())
    farm.rig.save_placed(record)
    var versions = List[String]()
    versions.append("1.0.0")
    versions.append("2.0.0")
    for version in versions:
        _ = farm.publish_placed("new", version, None)
    var gate = farm.launcher.hold("new", Step.PREPARE)
    var installing = spawn_order(daemon, farm.install("new", "1.0.0", 1))
    gate.entered(installing)

    var status = daemon.status()
    var want_names = List[String]()
    want_names.append("api")
    want_names.append("db")
    want_names.append("ghost")
    want_names.append("new")
    want_names.append("web")
    var want_lives = List[Lifecycle]()
    want_lives.append(Lifecycle.RUNNING)
    want_lives.append(Lifecycle.ABSENT)
    want_lives.append(Lifecycle.REMOVING)
    want_lives.append(Lifecycle.INSTALLING)
    want_lives.append(Lifecycle.REMOVING)
    assert_equal(len(status.services), len(want_names), "the services listed")
    for i in range(len(want_names)):
        assert_equal(String(status.services[i].service), want_names[i], "service " + String(i))
        assert_true(
            status.services[i].lifecycle == want_lives[i],
            want_names[i] + ": " + String(status.services[i].lifecycle),
        )
    var last = status.services[4].uninstall.value().copy()
    assert_equal(last.order_try, 7, "the uninstall's try")
    assert_true(last.finished.verdict == Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT), "the uninstall's verdict")

    assert_equal(last.finished.reason, Optional[String]("drain"))
    # A service that runs a release reports its last order from its step record.
    assert_false(Bool(status.services[0].last_result()), "api ran no order through this daemon")
    assert_false(Bool(status.services[0].uninstall), "api has no uninstall")
    gate.release()
    _ = installing.result()

    # Once the uninstall is done, the service is no longer listed.
    farm.open_up()
    var done = daemon.order(uninstall_order("web", 8))
    assert_true(_succeeded(done), String(done))
    var after = daemon.status()
    for i in range(len(after.services)):
        assert_true(String(after.services[i].service) != "web", "web is no longer listed")


# Proves that with a `placed.json` that cannot be read an uninstall and a force are refused `link_failed`, an install or update is
# refused the same, the start resumes no uninstall and alerts, and `Status` still answers. Catches a `placed.json` that cannot be
# read taken as one without tombstones by anything that changes the host.
def test_a_placed_json_that_cannot_be_read_holds_every_change() raises:
    var farm = StdHost.new("placed-garbled")
    farm.rig.running("web", "1.0.0")
    farm.rig.running("api", "1.0.0")
    _ = farm.publish("web", "2.0.0")
    _ = farm.publish("api", "2.0.0")
    var garbled = String("{")
    write_private(farm.rig.host_path("/placed/placed.json"), garbled.as_bytes())
    var pair = alerting(farm.daemon())
    var daemon = pair[0].copy()
    var alerts = pair[1].copy()
    _assert_link_failed(daemon.order(uninstall_order("web", 1)))
    _assert_link_failed(daemon.order(farm.force("web", "2.0.0", 1, 1)))
    _assert_link_failed(daemon.order(farm.update("api", "2.0.0", 1)))
    _ = daemon.status()
    mkdir_p(farm.rig.state)
    var report = boot_pass(daemon)
    assert_true(report.boot_id_written, "the boot id is written")
    var alerted = False
    var seen = lines(alerts)
    for line in seen:
        if "alert=start_incomplete" in line and "placed.json" in line:
            alerted = True
    assert_true(alerted, String(len(seen)) + " alert lines, none of start_incomplete about placed.json")
    assert_equal(len(farm.launcher.runs()), 0, "no step ran")
    assert_equal(len(farm.launcher.additive_runs()), 0, "no additive step ran")


# Proves a tombstone that has not run its hook, for a service whose `current` is gone, or whose manifest has no `uninstall`
# bound, or whose seal is gone, is interrupted with nothing removed, and stays; the start resumes none of them and says why; and
# the service is still `removing`. Catches a tombstone whose uninstall resumes into a release it cannot run.
def test_a_tombstone_whose_release_cannot_run_the_hook_is_interrupted() raises:
    var farm = StdHost.new("tombstone-unrunnable")
    var daemon = farm.daemon()
    _installed(farm, daemon, "web")
    _ = farm.publish_placed("api", "1.0.0", None)
    var api = daemon.order(farm.install("api", "1.0.0", 1))
    assert_true(api.kind == Reply.FINISHED, String(api))
    _installed(farm, daemon, "db")
    unlink(join(join(farm.rig.packages_dir, "web"), "current"))
    unlink(join(join(farm.rig.packages_dir, "db"), "1.0.0.seal"))
    var record = farm.rig.placed_record()
    var services = List[String]()
    services.append("web")
    services.append("api")
    services.append("db")
    for service in services:
        record.put_tombstone(service, Tombstone())
    farm.rig.save_placed(record)
    var refusals = List[Refusal]()
    refusals.append(Refusal.RELEASE_UNREADABLE)
    refusals.append(Refusal.UNINSTALL_UNSUPPORTED)
    refusals.append(Refusal.RELEASE_UNREADABLE)
    for i in range(len(services)):
        var reply = daemon.order(uninstall_order(services[i], 1))
        assert_true(reply.refusal() == Optional[Refusal](refusals[i]), services[i] + ": " + String(reply))
        assert_true(reply.kind == Reply.INTERRUPTED, String(reply))
        assert_true(_exists(join(join(farm.rig.packages_dir, services[i]), "1.0.0")), services[i] + ": the version stays")
    assert_equal(len(farm.rig.placed_record().tombstone_services()), 3, "the tombstones stay")
    assert_equal(len(farm.launcher.additive_runs()), 0, "no additive step ran")
    # The start resumes neither, and says why.
    var report = boot_pass(daemon)
    for service in services:
        assert_true(report.services.of(service).outcome.kind == Outcome.INTERRUPTED, service)
    assert_true(daemon.ctx.lifecycle(name("web")) == Lifecycle.REMOVING, "web is still removing")
    assert_true(_exists(farm.rig.dir.path), "the host's files stay")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
