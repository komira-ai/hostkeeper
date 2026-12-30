# =============================================================================
# test_apt_lifecycle.mojo -- the daemon runs the repository installer's `apt` backend (packages-repositories.md section 4): an
# order whose entry is an `apt` entry is staged into a sealed version directory with its `target.json`, activated before `cutover`,
# rolled back from the kept previous version with no fetch, uninstalled by a purge, and observed for drift at each heartbeat; each
# failure is the outcome, class and reason of section 4.5.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/apt.rs, all six of its tests:
# an_apt_package_installs_updates_rolls_back_and_is_removed_from_a_file_repository,
# a_rollback_installs_the_kept_previous_version_with_the_repository_gone,
# drift_is_reported_at_the_heartbeat_and_repaired_by_the_next_update,
# a_stage_that_fails_is_the_orders_verdict_and_leaves_nothing, a_stage_that_fails_says_why_in_the_log and
# a_hook_only_apt_package_installs_with_no_run_unit_and_is_unmonitored. None is left out.
#
# Every test runs on the apt host of the harness (`StdApt`: the repository installer's fake of apt and dpkg answers the tool runs
# of the daemon's step launcher, over a `file:` repository). A fault of the fake is its setter (`set_script_fails_for`,
# `set_health`). The heartbeat's observer (`DaemonObserver` of the Rust `link_adapters`) belongs to the link (step H18): the two
# things the tests read of it are `_drift` (the drift of `link_adapters::drift`, composed of the daemon's own `linked_version`,
# `target.read()` and `Repository.drift`) and `_unmonitored` (the state `observer::observe` gives the service).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.repository import Drift
from hostkeeper_observe.observe import ServiceState
from hostkeeper_proto.release import Manifest
from hostkeeper_placed.rig import there
from hostkeeper_steps._sys import join, list_names
from hostkeeper_hook import Class, Step, Verdict

from hostkeeper_daemon.installed import CURRENT, linked_version
from hostkeeper_daemon.observer import observe
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.target import TARGET_FILE
from hostkeeper_daemon.target import read as read_target
from hostkeeper_daemon.testing_apt import (
    APT_SERVICE,
    HOOK_PROGRAM,
    PROGRAM,
    UNIT,
    URI,
    StdApt,
    TestDaemon,
    apt_entry,
    held,
    hooked_entry,
    labels_since,
    linked,
    open_up,
    package,
    recorded,
    unit_calls,
)
from hostkeeper_daemon.testing_apt_a import (
    deferred,
    failed_before,
    install_of,
    is_dir,
    is_file,
    is_link,
    same_inst,
    same_target,
    update_of,
)
from hostkeeper_daemon.testing_assert import alerting, lines, name, succeeded
from hostkeeper_daemon.testing_orders import install_order, uninstall_order, update_order, with_entry
from hostkeeper_install.fakes_apt import Deb, Health
from hostkeeper_daemon.reply import Reply


def _drift(daemon: TestDaemon, service: String) raises -> Optional[Drift]:
    """The drift the heartbeat reports of `service`: for the version `current` names, which a repository installer staged, the
    version the package manager shows against the one `placed.json` records, when they differ; none for every other service."""
    var version = linked_version(daemon.ctx.dirs.packages, name(service), CURRENT)
    if not version:
        return Optional[Drift]()
    var dir = join(join(daemon.ctx.dirs.packages, service), version.value().as_str())
    var entry = read_target(dir)
    if not entry:
        return Optional[Drift]()
    return daemon.ctx.repository().drift(name(service), entry.value())


def _unmonitored(daemon: TestDaemon, service: String) raises -> Bool:
    """Whether the observation of `service` says it has nothing to monitor: no run unit and no health URL."""
    var seen = observe(
        daemon.observer(),
        daemon.ctx.dirs.packages,
        binary_dir(daemon.ctx.dirs.state),
        daemon.ctx.own_version,
        name(service),
    )
    return Bool(seen) and seen.value().state.kind == ServiceState.UNMONITORED


# Proves the lifecycle of an `apt` service in the daemon: an install stages the version (sealed, `target.json`, `tree/` and the kept
# `apt/` index and package), activates it before `cutover` (installed, held, recorded done in `placed.json`) and restarts its unit in
# the built-in `cutover`, with no hook step run; an update moves the package and keeps the previous version; an update whose install
# fails in a maintainer script is rolled back to the previous version from its own copy of the index, with every repository gone,
# and ends `Failed`, `release`, `dpkg_error`; an uninstall purges the package, drops its record and leaves nothing of the service.
# Catches an apt entry that the daemon defers, fetches as an artifact, or installs without the hold, the record or the rollback.
def test_an_apt_package_installs_updates_rolls_back_and_is_removed_from_a_file_repository() raises:
    var apt = StdApt.new("apt-lifecycle")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    var two = apt.publish(package("2.0.0-1"))
    var three = apt.publish(package("3.0.0-1"))

    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("1.0.0-1")))
    assert_equal(len(apt.rig.launcher.steps(APT_SERVICE)), 0)
    var dir = apt.version_dir("1.0.0")
    var sealed = read_target(dir)
    assert_true(Bool(sealed), "a target.json")
    assert_true(same_target(sealed.value(), apt_entry("1.0.0-1", one)))
    assert_true(is_file(join(join(dir, "tree"), PROGRAM)))
    assert_true(is_link(join(dir, "tree/usr/lib/web/current")))
    assert_true(is_dir(join(dir, "apt")))
    assert_true(is_file(join(join(apt.rig.packages_dir, APT_SERVICE), "1.0.0.seal")))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))
    var record = recorded(daemon)
    assert_true(Bool(record), "an installed entry")
    assert_equal(record.value().installer, "apt")
    assert_equal(record.value().package, Optional[String](APT_SERVICE))
    assert_equal(record.value().version, Optional[String]("1.0.0-1"))
    assert_equal(record.value().repository, Optional[String]("komira-stable"))
    assert_false(record.value().pending)
    var link = "/etc/systemd/system/multi-user.target.wants/web.service"
    assert_true(link in record.value().links)
    assert_true(is_link(apt.rig.host_path(link)))
    var started: List[String] = ["stop " + String(UNIT), "start " + String(UNIT)]
    assert_equal(unit_calls(apt), started)

    assert_equal(daemon.order(update_of("2.0.0", "2.0.0-1", two, 2)), succeeded())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("2.0.0-1")))
    assert_equal(linked(apt, "current"), Optional[String]("2.0.0"))
    assert_equal(linked(apt, "previous"), Optional[String]("1.0.0"))

    apt.host.set_script_fails_for("3.0.0-1")
    var fetches = len(apt.host.calls())
    var ended = daemon.order(update_of("3.0.0", "3.0.0-1", three, 3))
    assert_equal(ended, failed_before(Class.RELEASE, "dpkg_error"))
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("2.0.0-1")))
    assert_equal(linked(apt, "current"), Optional[String]("2.0.0"))
    var after = labels_since(apt, fetches)
    var rollback = -1
    for i in range(len(after)):
        if after[i] == "apt-get install":
            rollback = i
    assert_true(rollback >= 0, "the rollback's install")
    var fetched = False
    for i in range(rollback, len(after)):
        if after[i] == "apt-get update" or after[i] == "apt-get download":
            fetched = True
    assert_false(fetched, "the rollback fetched nothing: " + String(len(after)) + " runs")
    var now = recorded(daemon)
    assert_true(Bool(now) and now.value().version == Optional[String]("2.0.0-1"))

    open_up(join(apt.rig.packages_dir, APT_SERVICE))
    assert_equal(daemon.order(uninstall_order(APT_SERVICE, 4)), succeeded())
    assert_false(Bool(apt.host.installed(APT_SERVICE)))
    assert_false(Bool(recorded(daemon)))
    assert_false(apt.rig.there(link))
    assert_false(there(join(apt.rig.packages_dir, APT_SERVICE)))
    assert_true("dpkg --purge" in apt.host.labels())


# Proves a rollback needs neither the repository nor the network: an update whose install fails is ordered again with every
# repository gone; its version is on the host, so nothing is fetched, and the rollback installs the previous version from its sealed
# copy. Catches a rollback, or a staged version ordered again, that runs `apt-get update` or downloads a package.
def test_a_rollback_installs_the_kept_previous_version_with_the_repository_gone() raises:
    var apt = StdApt.new("apt-rollback-offline")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    var two = apt.publish(package("2.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    apt.host.set_script_fails_for("2.0.0-1")
    assert_equal(daemon.order(update_of("2.0.0", "2.0.0-1", two, 2)), failed_before(Class.RELEASE, "dpkg_error"))
    assert_true(is_file(join(apt.version_dir("2.0.0"), TARGET_FILE)), "2.0.0 stays staged")
    apt.host.empty_repositories()
    var seen = len(apt.host.calls())
    var again = with_entry(update_order(APT_SERVICE, "2.0.0", two, 3), apt_entry("2.0.0-1", two))
    assert_equal(daemon.order(again), failed_before(Class.RELEASE, "dpkg_error"))
    var labels = labels_since(apt, seen)
    var fetched = False
    for label in labels:
        if label == "apt-get update" or label == "apt-get download":
            fetched = True
    assert_false(fetched, "nothing was fetched: " + String(len(labels)) + " runs")
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("1.0.0-1")))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))


# Proves drift is reported at the heartbeat and repaired by the next install: a clean host has no drift; a package moved by hand is
# reported with the version found and the one recorded; the next update installs the desired version over it and ends `Succeeded`
# with the reason `drift_repaired`; the heartbeat after it has no drift again. Catches a drift report that is never sent, or a repair
# that fails the update.
def test_drift_is_reported_at_the_heartbeat_and_repaired_by_the_next_update() raises:
    var apt = StdApt.new("apt-drift")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    var two = apt.publish(package("2.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    assert_false(Bool(_drift(daemon, APT_SERVICE)))

    apt.host.set_installed(APT_SERVICE, "0.9.0-1", "i", False)
    var found = _drift(daemon, APT_SERVICE)
    assert_true(
        found == Optional[Drift](Drift(Optional[String]("0.9.0-1"), Optional[String]("1.0.0-1"))),
        "the drift of the package moved by hand",
    )
    var repaired = daemon.order(update_of("2.0.0", "2.0.0-1", two, 2))
    assert_equal(repaired, Reply.finished(Verdict.succeeded(False), Optional[String]("drift_repaired"), False))
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("2.0.0-1")))
    assert_false(Bool(_drift(daemon, APT_SERVICE)))


# Proves the stage's failures are the order's verdict before anything changes on the host (packages-repositories.md section 4.5): a
# version the index does not list is `Deferred`, `not_in_repository`; an index whose SHA-256 is not the pin is `Failed`, `release`,
# `package_digest_mismatch`; a repository that cannot be reached is `Deferred`, `fetch_failed`; an entry naming a repository the host
# does not configure is `Failed`, `environment`, `repository_unknown`. None leaves a version directory or a record. Catches a stage
# failure reported as a refusal without its class, or one that leaves a half version behind.
def test_a_stage_that_fails_is_the_orders_verdict_and_leaves_nothing() raises:
    var apt = StdApt.new("apt-stage-fails")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    var unlisted = with_entry(install_order(APT_SERVICE, "1.1.0", one, 1), apt_entry("1.1.0-1", one))
    assert_equal(daemon.order(unlisted), deferred("not_in_repository"))
    var other = String("0") * 64
    var mismatch = with_entry(install_order(APT_SERVICE, "1.0.0", other, 2), apt_entry("1.0.0-1", other))
    assert_equal(daemon.order(mismatch), failed_before(Class.RELEASE, "package_digest_mismatch"))
    var unknown = apt_entry("1.0.0-1", one)
    unknown.repository = Optional[String]("elsewhere")
    var order = with_entry(install_order(APT_SERVICE, "1.0.0", one, 3), unknown)
    assert_equal(daemon.order(order), failed_before(Class.ENVIRONMENT, "repository_unknown"))
    apt.host.set_health(URI, Health.unreachable())
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", one, 4)), deferred("fetch_failed"))
    assert_false(Bool(apt.host.installed(APT_SERVICE)))
    assert_false(Bool(recorded(daemon)))
    var left = _names(join(apt.rig.packages_dir, APT_SERVICE))
    assert_equal(len(left), 0, "nothing is left: " + String(len(left)) + " entries")
    assert_false(is_file(join(apt.version_dir("1.0.0"), TARGET_FILE)))


# Proves a stage that fails or defers says why in the daemon's log, which the verdict does not carry: one line per order, at warn
# level for a deferral and at error level for a failure, naming the service, the reason and the installer's detail. Catches a stage
# failure whose apt message is lost, leaving an operator only the reason.
def test_a_stage_that_fails_says_why_in_the_log() raises:
    var apt = StdApt.new("apt-stage-log")
    var armed = alerting(apt.daemon())
    var daemon = armed[0].copy()
    var log = armed[1].copy()
    var one = apt.publish(package("1.0.0-1"))
    var unlisted = with_entry(install_order(APT_SERVICE, "1.1.0", one, 1), apt_entry("1.1.0-1", one))
    assert_equal(daemon.order(unlisted), deferred("not_in_repository"))
    var other = String("0") * 64
    var mismatch = with_entry(install_order(APT_SERVICE, "1.0.0", other, 2), apt_entry("1.0.0-1", other))
    assert_equal(daemon.order(mismatch), failed_before(Class.RELEASE, "package_digest_mismatch"))
    var said = lines(log)
    var want: List[String] = [
        "hostkeeper daemon: level=warn alert=stage_failed service=web: not_in_repository: "
        "the repository komira-stable lists no web 1.1.0-1 for amd64",
        "hostkeeper daemon: level=error alert=stage_failed service=web: package_digest_mismatch: "
        "the index's SHA-256 of web 1.0.0-1 is " + one + ", not the order's " + other,
    ]
    assert_equal(said, want)
    _ = apt^


def _names(dir: String) -> List[String]:
    """The names in the directory `dir`; none when it is not there."""
    try:
        return list_names(dir)
    except:
        return List[String]()


def _config_package(version: String) -> Deb:
    """The config package of the service at `version` (hostgroups.md section 6.1): its file under `/etc/web/` and its hook program,
    and no unit file."""
    return (
        Deb.new(String(APT_SERVICE), version, "amd64")
        .file("etc/web/web.toml", 0o644, 'version = "' + version + '"\n')
        .file(String(HOOK_PROGRAM), 0o755, "#!/bin/sh\nexit 0\n")
    )


# Proves a config package installs end to end from an apt entry: a manifest with a hook command and no `run` unit is staged,
# activated, installed, held and recorded with no enablement link, the hook's `cutover` runs, `current` names it, the daemon stops
# and starts no unit, and the heartbeat reports the service `unmonitored` with no drift. Catches a hook-only apt entry refused
# `manifest_invalid` for its 0 run units before the stage, so no Linux host group can take a config package.
def test_a_hook_only_apt_package_installs_with_no_run_unit_and_is_unmonitored() raises:
    var apt = StdApt.new("apt-hook-only")
    var daemon = apt.daemon()
    var one = apt.publish(_config_package("1.0.0-1"))
    var command: List[String] = ["/" + String(HOOK_PROGRAM), "update-hook"]
    var target = hooked_entry("1.0.0-1", one, command)
    var made = target.manifest.take()
    made.run = List[String]()
    target.manifest = Optional[Manifest](made^)
    var order = with_entry(install_order(APT_SERVICE, "1.0.0", one, 1), target)
    assert_equal(daemon.order(order), succeeded())
    assert_true(same_inst(apt.host.installed(APT_SERVICE), held("1.0.0-1")))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))
    var tree = join(apt.version_dir("1.0.0"), "tree")
    assert_true(is_file(join(tree, "etc/web/web.toml")))
    assert_true(is_file(join(tree, HOOK_PROGRAM)))
    var record = recorded(daemon)
    assert_true(Bool(record), "an installed entry")
    assert_equal(record.value().version, Optional[String]("1.0.0-1"))
    assert_equal(len(record.value().links), 0)
    assert_false(record.value().pending)
    assert_false(apt.rig.there("/etc/systemd/system"))
    var ran = apt.rig.launcher.steps(APT_SERVICE)
    var cutover = False
    for step in ran:
        if step == Step.CUTOVER:
            cutover = True
    assert_true(cutover, "the hook's cutover ran")
    assert_equal(len(unit_calls(apt)), 0)
    assert_true(_unmonitored(daemon, APT_SERVICE))
    assert_false(Bool(_drift(daemon, APT_SERVICE)))
    _ = apt^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
