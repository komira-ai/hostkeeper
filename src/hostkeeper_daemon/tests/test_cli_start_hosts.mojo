# =============================================================================
# test_cli_start_hosts.mojo -- the start of `hostkeeper daemon` on a platform's ports, and its serving until it is asked to end.
# =============================================================================
#
# The port of the parts of crates/hostkeeper-daemon/src/cli.rs (`daemon`, `start_and_serve`, `start_with`, lines 395 to 420 and
# 672 to 704) that tests/assemble.rs and tests/startup.rs reach with a Linux host's own ports: the ports each platform's daemon
# maker builds, a start over the ports a maker makes, the serving that ends when the daemon is asked to end, and the choice of the
# platform's ports by `run_daemon`.
#
# Changes from the Rust:
#   * The ports of a test's start are the rig's (`_RigMaker`, a `PortsMaker` that hands out `rig.ports()`): the daemon makers' ports
#     run `systemctl`, `rc-service` and the unit directories of the host, which a test may not touch. The makers themselves are
#     asked for their ports, which are read and never run.
#   * Serving ends at `Terminated.already()` where production waits for the process's SIGTERM (`serve_platform`'s `until`); the
#     `serve_until` loop, which the Rust `serve_until` tests of tests/serves_nothing.rs exercise, is the same code.
#   * `serve_on` is the platform choice of `run_daemon` with the platform and the host's files given.
# Not ported: the start of a Mac (step H29). No test asserts a time, and none needs root.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_steps._sys import lstat
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon.boot_types import Stage
from hostkeeper_daemon.cli_notify import HostNotifier, HostWatchdog
from hostkeeper_daemon.cli_start import (
    OpenrcDaemonHost,
    SystemdDaemonHost,
    run_daemon,
    serve_on,
    serve_platform,
    start_via,
)
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon.defaults import DEADMAN_POLL_SECS
from hostkeeper_daemon.host_files import ConsoleFiles, HostFiles
from hostkeeper_daemon.local import PortsMaker
from hostkeeper_daemon.platform import PlatformKind
from hostkeeper_daemon.settings import EXIT_CONFIG, EXIT_FAILED, LOCK_FILE, Settings
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.state_lock import try_hold
from hostkeeper_daemon.terminate import Terminated
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_packages import FakeNotifier
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_rig import PlainRig


struct _RigMaker(PortsMaker, Copyable, Movable):
    """The maker whose ports are the rig's own (fakes under the scratch directory): what a test's start runs on."""

    comptime Ports = TestPorts[NoHook]

    var rig: PlainRig

    def __init__(out self, rig: PlainRig):
        self.rig = rig.copy()

    def make(
        self, config: DaemonConfig, settings: Settings, files: HostFiles, own_version: HostkeeperVersion
    ) raises StartError -> Self.Ports:
        return self.rig.ports()


def _files(rig: PlainRig) -> HostFiles:
    """The host's files of the rig, none of them there."""
    return HostFiles(
        stores=rig.dir.join("stores.toml"),
        pki=rig.dir.join("pki"),
        console=Optional[ConsoleFiles](),
        repositories=Optional[String](),
        os_root=rig.dir.join("os"),
    )


def _refused_serve(kind: PlatformKind, settings: Settings, rig: PlainRig) raises -> StartError:
    """The error `serve_on` of `kind` stops with; the test fails when it serves."""
    try:
        serve_on(kind, settings, _files(rig), own_version(), HostNotifier.of_none(), HostWatchdog.of_none())
    except e:
        return e^
    raise Error("the daemon served")


# Proves the daemon's systemd maker builds the ports of a systemd host whose prune is the daemon's own: the unit directory is
# systemd's, the packages directory is the settings', the dead-man's poll is `DEADMAN_POLL_SECS`, and the prune is not the one that
# deletes nothing (the running daemon keeps what `--keep-versions` says). Catches a daemon given the prune of a one-verb run, or
# another platform's directories.
def test_the_systemd_daemon_host_makes_the_ports_of_a_systemd_host() raises:
    var rig = PlainRig.new("cli-start-systemd-host", NoHook())
    var ports = SystemdDaemonHost().make(rig.daemon_config(), rig.settings(), _files(rig), own_version())
    assert_false(ports.prune.keep_all, msg="the prune is the daemon's")
    assert_equal(ports.roots.unit_dir(), "/etc/systemd/system")
    assert_equal(ports.roots.packages().dir(), rig.packages_dir)
    assert_true(ports.poll_secs == Optional[UInt64](DEADMAN_POLL_SECS), msg="the dead-man's poll")
    _ = rig^
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the daemon's OpenRC maker builds the ports of an OpenRC host whose prune is the daemon's own: the init script directory
# is OpenRC's, the packages directory is the settings', and the prune is not the one that deletes nothing. Catches an Alpine
# daemon given systemd's directories or the prune of a one-verb run.
def test_the_openrc_daemon_host_makes_the_ports_of_an_openrc_host() raises:
    var rig = PlainRig.new("cli-start-openrc-host", NoHook())
    var ports = OpenrcDaemonHost().make(rig.daemon_config(), rig.settings(), _files(rig), own_version())
    assert_false(ports.prune.keep_all, msg="the prune is the daemon's")
    assert_equal(ports.roots.unit_dir(), "/etc/init.d")
    assert_equal(ports.roots.packages().dir(), rig.packages_dir)
    assert_true(ports.poll_secs == Optional[UInt64](DEADMAN_POLL_SECS), msg="the dead-man's poll")
    _ = rig^
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a start over a maker's ports runs to ready: with a config that loads, the state directories are made, the ports are the
# maker's, the boot pass runs to the readiness notice, the notifier is told once, and the daemon holds the state directory's lock
# until it ends (a second hold fails while it lives, and succeeds after). Catches a start that does not make the ports it is given,
# does not tell the notifier, or lets go of the lock.
def test_a_start_over_a_makers_ports_reaches_ready_and_holds_the_lock() raises:
    var rig = PlainRig.new("cli-start-via", NoHook())
    var notifier = FakeNotifier.new(Notes())
    var started = start_via(rig.settings(), _files(rig), own_version(), _RigMaker(rig), notifier.copy())
    var report = started.boot_report()
    var ready = False
    for i in range(len(report.stages)):
        if report.stages[i] == Stage.READY:
            ready = True
    assert_true(ready, msg="the boot pass reached the readiness notice")
    assert_equal(notifier.sent(), 1)
    assert_true(Bool(lstat(rig.state + "/" + LOCK_FILE)), msg="the lock file")
    assert_false(Bool(try_hold(rig.state)), msg="the lock is held while the daemon lives")
    started^.end()
    var held = try_hold(rig.state)
    assert_true(Bool(held), msg="the lock is free once the daemon ends")
    held.take().release()
    _ = rig^
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves serving ends at the end it is given and lets go of the state directory: a daemon started on a maker's ports serves with
# the end already set, returns at once, and has released the lock; its state directory and lock file were made. Catches a serve
# that does not return at its end, or one that keeps the lock after it.
def test_serving_returns_at_its_end_and_releases_the_lock() raises:
    var rig = PlainRig.new("cli-start-serve", NoHook())
    serve_platform(
        rig.settings(),
        _files(rig),
        own_version(),
        _RigMaker(rig),
        HostNotifier.of_none(),
        HostWatchdog.of_none(),
        Optional[Terminated](Terminated.already()),
    )
    assert_true(Bool(lstat(rig.state + "/" + LOCK_FILE)), msg="the daemon started")
    var held = try_hold(rig.state)
    assert_true(Bool(held), msg="the lock is free after serving")
    held.take().release()
    _ = rig^
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves each platform is served on its own arm and a Mac is refused: on a systemd host and on an OpenRC host a config that is not
# there stops the daemon as a config error naming the file, before the state directory is made (the status of a config error);
# a Mac is `no_adapters` naming macOS, with the failure status, before any file is read. Catches a platform that is not served,
# or a Mac served on another platform's ports.
def test_each_platform_is_served_on_its_own_ports_and_a_mac_is_refused() raises:
    var rig = PlainRig.new("cli-start-platforms", NoHook())
    var settings = rig.settings()
    settings.config = rig.dir.join("no-such.toml")
    var kinds: List[PlatformKind] = [PlatformKind.LINUX, PlatformKind.OPENRC]
    for i in range(len(kinds)):
        var error = _refused_serve(kinds[i], settings, rig)
        assert_equal(error.kind, StartError.CONFIG, String(error))
        assert_true(String(error).startswith(settings.config + ": "), msg=String(error))
        assert_equal(error.exit_code(), EXIT_CONFIG)
        assert_false(Bool(lstat(rig.state)), "the state directory is not made")
    # Only a build for another system than macOS has no macOS adapters; a Mac's build has them, and a serve with them would reach
    # for the Mac's real launchd directories.
    comptime if not CompilationTarget.is_macos():
        var mac = _refused_serve(PlatformKind.MACOS, settings, rig)
        assert_equal(mac.kind, StartError.NO_ADAPTERS)
        assert_equal(String(mac), "this build of hostkeeper has no adapters for macOS")
        assert_equal(mac.exit_code(), EXIT_FAILED)
    _ = rig^
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves `hostkeeper daemon` takes its arguments after the program's name and stops at a config it cannot load: with a hand-over
# that is not pending, the daemon is not exec'd, and a config that is not there stops it as a config error naming the file with the
# config status. Catches a daemon that goes on past a config that does not load, or one that execs with nothing pending.
def test_the_daemon_with_arguments_stops_at_a_config_it_cannot_load() raises:
    var rig = PlainRig.new("cli-start-run-daemon", NoHook())
    var settings = rig.settings()
    settings.config = rig.dir.join("no-such.toml")
    var args: List[String] = ["hostkeeper", "daemon", "--config", settings.config]
    var error = Optional[StartError]()
    try:
        run_daemon(
            settings,
            UInt64(60),
            LinuxScope(LinuxScope.SECURITY),
            HostNotifier.of_none(),
            HostWatchdog.of_none(),
            args,
        )
    except e:
        error = Optional[StartError](e^)
    assert_true(Bool(error), msg="the daemon was stopped")
    # A Mac makes its daemon config from the managed preferences, whatever `--config` names: a config error all the same, and the
    # same status.
    comptime if CompilationTarget.is_macos():
        assert_equal(error.value().kind, StartError.MAC_CONFIG, String(error.value()))
        assert_true(
            String(error.value()).startswith("the daemon config is not made from the managed preferences: "),
            msg=String(error.value()),
        )
    else:
        assert_equal(error.value().kind, StartError.CONFIG, String(error.value()))
        assert_true(String(error.value()).startswith(settings.config + ": "), msg=String(error.value()))
    assert_equal(error.value().exit_code(), EXIT_CONFIG)
    _ = rig^
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
