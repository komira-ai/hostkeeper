# =============================================================================
# test_ports_launchd_host.mojo -- the ports of a Mac under launchd (`LaunchdPorts`) and the macOS adapters (`mac_adapters`) they are
# made of: built over a scripted `launchctl` and a fake runner of `ps` and `sysctl`, and read through the accessors of `DaemonPorts`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/mac_adapters.rs for the set of the Mac (`Adapters::macos`): the Mac's set is launchd's
# and not another platform's, each of its two `launchctl` runs is the one it was given, and its unit control reads the plist
# directory when it is made.
#
# Deviations from the Rust: `Adapters::for_platform` does not exist (three platforms are three types: `mac_adapters` is the Mac's);
# the process probe over `proc_pidpath` is the launchd package's own test; the unload wait is the clock and the seconds given to
# `mac_adapters`; `own_job` and the update account are not ported.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.announce import Announcement, Family
from hostkeeper_install.repository_config import Repositories
from hostkeeper_install.version_fs import Owner
from hostkeeper_launchd.bootid import SysctlBootId
from hostkeeper_launchd.launcher import LaunchdLauncher
from hostkeeper_launchd.launchctl import LaunchctlOutput
from hostkeeper_launchd.testing import FakeLaunchctl, FakePace
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.ports import CommandOutput
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import mkdir_p, symlink
from hostkeeper_steps.clock import SystemClock

from hostkeeper_daemon.adapters import MacAdapters, PRINT_DEADLINE_MS, mac_adapters
from hostkeeper_daemon.defaults import DEADMAN_POLL_SECS
from hostkeeper_daemon.hook_log import StderrLog
from hostkeeper_daemon.platform import HostPlatform, PlatformKind
from hostkeeper_daemon.ports import HostParts
from hostkeeper_daemon.ports_launchd import LaunchdPorts
from hostkeeper_daemon.repository_ports import RepositoryPorts
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_rig import PlainRig

comptime Ports = LaunchdPorts[FakeLaunchctl, FakeCommandRunner, FakePace]
comptime Set = MacAdapters[FakeLaunchctl, FakePace, FakeCommandRunner]


def _launcher(rig: PlainRig, steps: FakeLaunchctl) -> LaunchdLauncher[FakeLaunchctl, FakePace, StderrLog]:
    return LaunchdLauncher[FakeLaunchctl, FakePace, StderrLog](
        steps, FakePace(), rig.dir.join("steps"), StderrLog()
    )


def _platform(rig: PlainRig) -> HostPlatform:
    var platform = HostPlatform.macos()
    platform.unit_dir = rig.dir.join("LaunchDaemons")
    return platform^


def _clock(runner: FakeCommandRunner) -> SystemClock[SysctlBootId[FakeCommandRunner]]:
    return SystemClock[SysctlBootId[FakeCommandRunner]](SysctlBootId[FakeCommandRunner](runner.copy()))


def _set(rig: PlainRig, units: FakeLaunchctl, print_: FakeLaunchctl, pids: FakeCommandRunner) raises -> Set:
    mkdir_p(_platform(rig).unit_dir)
    return mac_adapters[FakeLaunchctl, FakePace, FakeCommandRunner](
        _platform(rig), _launcher(rig, FakeLaunchctl()), units, _clock(pids), UInt64(9), print_, pids
    )


def _parts(rig: PlainRig) -> HostParts:
    var installers = List[Installer]()
    installers.append(Installer.MACOS_PKG)
    var repository = RepositoryPorts(rig.packages_dir, String("/"), Repositories(), Owner.root())
    return HostParts(Announcement(installers^, Optional[Family]()), repository^)


def _ports(rig: PlainRig, units: FakeLaunchctl, print_: FakeLaunchctl, pids: FakeCommandRunner) raises -> Ports:
    mkdir_p(_platform(rig).unit_dir)
    try:
        return Ports.host_on(
            _platform(rig),
            rig.settings(),
            own_version(),
            _parts(rig),
            _launcher(rig, FakeLaunchctl()),
            units,
            _clock(pids),
            print_,
            pids,
        )
    except e:
        raise Error("the ports were refused: " + String(e))


# Proves the Mac's set is launchd's and not another platform's: its kind, the plist directory the platform names, and the daemon's
# own job `dev.hostkeeper.hostkeeper`; and that its unit control and its observer's service manager run the two `launchctl`s they
# were given (the control's `print` of a job goes to the first, nothing to the second), a `daemon_reload` of a directory with no
# change runs nothing. Catches a Mac set over systemd's names or one whose control runs the observer's `launchctl`.
def test_the_mac_set_is_launchds_over_the_two_launchctls_it_is_given() raises:
    var rig = PlainRig.new("mac-adapters-set", NoHook())
    var units = FakeLaunchctl()
    var print_ = FakeLaunchctl()
    var adapters = _set(rig, units, print_, FakeCommandRunner())
    assert_true(adapters.kind == PlatformKind.MACOS)
    assert_equal(adapters.unit_dir, rig.dir.join("LaunchDaemons"))
    assert_equal(adapters.own_unit, "dev.hostkeeper.hostkeeper")
    adapters.units.daemon_reload()
    assert_equal(len(units.calls()), 0)
    var not_loaded = List[String]()
    not_loaded.append("print")
    not_loaded.append("system/dev.hostkeeper.hostkeeper")
    units.always(not_loaded, LaunchctlOutput.not_loaded())
    assert_false(adapters.units.is_active("dev.hostkeeper.hostkeeper"))
    assert_equal(len(units.calls()), 1)
    assert_equal(String(" ").join(units.calls()[0]), "print system/dev.hostkeeper.hostkeeper")
    assert_equal(len(print_.calls()), 0)
    assert_equal(Int(PRINT_DEADLINE_MS), 5000)
    _ = rig^


# Proves a plist directory whose link is no job label stops the set being made, naming the reason, and that `LaunchdPorts` turns it
# into a start that fails with the directory. Catches a Mac that starts with a unit control that has not read its directory.
def test_a_plist_directory_that_cannot_be_read_stops_the_ports() raises:
    var rig = PlainRig.new("mac-adapters-refused", NoHook())
    mkdir_p(_platform(rig).unit_dir)
    symlink("/nowhere", _platform(rig).unit_dir + "/not a label.plist")
    var refused = String()
    var made = False
    try:
        _ = Ports.host_on(
            _platform(rig),
            rig.settings(),
            own_version(),
            _parts(rig),
            _launcher(rig, FakeLaunchctl()),
            FakeLaunchctl(),
            _clock(FakeCommandRunner()),
            FakeLaunchctl(),
            FakeCommandRunner(),
        )
        made = True
    except e:
        assert_true(e.kind == StartError.IO)
        assert_equal(e.path, _platform(rig).unit_dir)
        refused = String(e)
    assert_false(made)
    assert_true(refused.startswith(_platform(rig).unit_dir + ": "))
    _ = rig^


# Proves the bundle of a Mac is launchd's over the host's files and the settings: the plist directory and the state directory of the
# host, the packages directory, the dead-man poll, the announcement it was given (`macos-pkg` among it), the observer's expected
# executables over the packages directory and the daemon's binary directory, and the unit control through the first `launchctl`.
# Catches a bundle that drops what the settings or the files say.
def test_the_host_ports_are_launchd_over_the_hosts_files() raises:
    var rig = PlainRig.new("ports-launchd-host", NoHook())
    var units = FakeLaunchctl()
    var ports = _ports(rig, units, FakeLaunchctl(), FakeCommandRunner())
    assert_equal(ports.roots.unit_dir(), rig.dir.join("LaunchDaemons"))
    assert_equal(ports.roots.packages().dir(), rig.packages_dir)
    assert_true(Bool(ports.poll_secs))
    assert_equal(ports.poll_secs.value(), DEADMAN_POLL_SECS)
    assert_equal(String(", ").join(ports.announcement_port().names()), "macos-pkg")
    assert_equal(ports.observer.expected.packages, rig.settings().packages_dir)
    assert_equal(ports.observer.expected.binaries.value(), binary_dir(rig.settings().state_dir))
    ports.units_port().daemon_reload()
    assert_equal(len(units.calls()), 0)
    assert_true(ports.repository_port().packages_dir == rig.packages_dir)
    assert_equal(ports.placement_port().fs.host_path("/../b"), "/b")
    _ = ports.launcher_port()
    _ = ports.prune_port()
    _ = ports.lock_point_port()
    _ = ports.packages_port()
    _ = ports.observer_port()
    assert_true(Bool(ports.deadman_port()))
    _ = rig^


# Proves the clock port reads its boot id through `sysctl` by the runner it was given, not from `/proc`: the boot session UUID the
# runner prints is the boot id, and the one command asked is `/usr/sbin/sysctl -n kern.bootsessionuuid`. Catches a Mac clock that
# reads the Linux boot id.
def test_the_clock_port_reads_the_boot_session_uuid_through_sysctl() raises:
    var rig = PlainRig.new("ports-launchd-clock", NoHook())
    var pids = FakeCommandRunner()
    var uuid = String("0b7c1a52-6e5c-4c3a-8f43-6c5b4d3a2e10\n")
    var bytes = List[UInt8]()
    for b in uuid.as_bytes():
        bytes.append(b)
    pids.then(CommandOutput(Optional[Int32](Int32(0)), bytes^, False))
    var ports = _ports(rig, FakeLaunchctl(), FakeLaunchctl(), pids)
    var id = ports.clock_port().boot_id()
    assert_equal(id.as_str(), "0b7c1a52-6e5c-4c3a-8f43-6c5b4d3a2e10")
    var calls = pids.calls()
    assert_equal(len(calls), 1)
    assert_equal(String(" ").join(calls[0].argv), "/usr/sbin/sysctl -n kern.bootsessionuuid")
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
