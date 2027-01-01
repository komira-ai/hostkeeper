# =============================================================================
# test_ports_systemd_accessors.mojo -- the ports of a Linux host under systemd, read through the accessors the daemon runs on:
# `launcher_port`, `clock_port`, `placement_port`, `units_port`, `packages_port`, `prune_port`, `lock_point_port`,
# `observer_port`, `deadman_port`, `announcement_port` and `repository_port` of `SystemdPorts`.
# =============================================================================
#
# The Rust has no test of its own for these: its `Ports` is a struct whose fields the tests read (`ports.units`, `ports.fs`),
# and `the_host_ports_are_built_from_flags_and_files_without_the_network` of tests/assemble.rs (ported in test_assemble) reads
# the fields of the host's build. Here the same bundle is read through the accessors of the trait `DaemonPorts`, which the daemon
# is generic over, so each accessor is seen to give the port the bundle holds.
#
# Deviations from the Rust, all of the shape of the language:
#   * The unit control runs `systemctl` through a `FakeCommandRunner` (`SystemdPorts` is generic over the runner), and the
#     announcement and the repository ports are given to `SystemdPorts.host()` as `HostParts`, as `host_parts` makes them.
#   * The observer's `systemctl show` is the host's: no test asks the observer's manager, so the observer is read through its
#     expected executables, which `observer_with` is given the packages directory and the daemon's binary directory.
#
# Not ported: none whole.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step
from hostkeeper_install.announce import Announcement, Family
from hostkeeper_install.repository_config import Repositories
from hostkeeper_install.version_fs import Owner
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.ports import CommandOutput
from hostkeeper_proto.release import Location, Target
from hostkeeper_release.installer import Installer
from hostkeeper_config.names import ServiceName
from hostkeeper_placed.roots import STATE_DIR, SYSTEMD_UNIT_DIR
from hostkeeper_steps.fakes import linux_only_here
from hostkeeper_steps.launcher import Bound, Invocation, StepCall

from hostkeeper_daemon.adapters import SYSTEMCTL_DEADLINE_MS
from hostkeeper_daemon.defaults import DEADMAN_POLL_SECS
from hostkeeper_daemon.ports import HostParts
from hostkeeper_daemon.ports_systemd import SystemdPorts
from hostkeeper_daemon.repository_ports import RepositoryPorts
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_rig import PlainRig

comptime LOCK_WAIT_SECS: UInt64 = 7
"""The seconds the repository ports of the bundle under test wait for the package manager's lock."""


# What both Linux platforms get from the host's files: the installer `apt` of a Debian host, and a lock waited for `LOCK_WAIT_SECS`.
def _parts(rig: PlainRig) -> HostParts:
    var installers = List[Installer]()
    installers.append(Installer.APT)
    var repository = RepositoryPorts(rig.packages_dir, String("/"), Repositories(), Owner.root()).with_lock_wait_secs(
        LOCK_WAIT_SECS
    )
    return HostParts(Announcement(installers^, Optional[Family](Family.DEB)), repository^)


# The ports of a Linux host under systemd over `systemctl`, as the host builds them from `rig`'s directories.
def _ports(rig: PlainRig, systemctl: FakeCommandRunner) -> SystemdPorts[FakeCommandRunner]:
    return SystemdPorts[FakeCommandRunner].host(rig.settings(), own_version(), _parts(rig), systemctl.copy())


def _ok() -> CommandOutput:
    return CommandOutput(Optional[Int32](Int32(0)), List[UInt8](), False)


# Proves the launcher port is the host's systemd launcher: a step whose hook is not there is refused by its path before anything
# is spawned, with the text of the hook that did not start. Catches a launcher port that is another launcher (the unwired one
# answers that it has none).
def test_the_launcher_port_is_the_systemd_launcher() raises:
    var rig = PlainRig.new("ports-systemd-launcher", NoHook())
    var ports = _ports(rig, FakeCommandRunner())
    var missing = rig.dir.join("no-such-hook")
    var invocation = Invocation(
        Step.PREPARE,
        Optional[String](rig.dir.join("packages/web")),
        Optional[String](rig.dir.join("params.toml")),
    )
    var call = StepCall("web", invocation^, List[String](), missing, "updater-web-prepare-1", Bound.unbounded())
    var refused = Optional[String]()
    try:
        _ = ports.launcher_port().run(call)
    except e:
        refused = Optional[String](String(e))
    assert_true(Bool(refused), "the launcher refuses a hook that is not there")
    assert_equal(refused.value(), "the hook did not start: " + missing + ": No such file or directory (os error 2)")
    _ = rig^


# Proves the clock port is the kernel's monotonic clock under the system's boot id: a read through the port is not after a read
# of the bundle's own clock a moment later, and the boot id can be read. Catches a clock port that counts from zero at each call
# or that has no boot id.
def test_the_clock_port_is_the_monotonic_clock_with_a_boot_id() raises:
    if linux_only_here("the clock port with a boot id", "the boot id of a Linux host is the kernel's boot_id file, which a Mac has not"):
        return
    var rig = PlainRig.new("ports-systemd-clock", NoHook())
    var ports = _ports(rig, FakeCommandRunner())
    var first = ports.clock_port().mono_secs()
    var second = ports.clock.mono_secs()
    assert_true(second >= first, "the clock does not run backwards: " + String(first) + " then " + String(second))
    _ = ports.clock_port().boot_id()
    _ = rig^


# Proves the placement port is where a Linux host keeps its things, read through the real filesystem under `/`: the state directory
# `STATE_DIR`, the systemd unit directory, the packages directory of the settings, and a path that climbs above the root is held at
# it. Catches a placement under another directory or a filesystem that is not rooted at `/`.
def test_the_placement_port_is_the_hosts_directories_under_root() raises:
    var rig = PlainRig.new("ports-systemd-placement", NoHook())
    var ports = _ports(rig, FakeCommandRunner())
    var placement = ports.placement_port()
    assert_equal(placement.roots.state_dir(), String(STATE_DIR))
    assert_equal(placement.roots.unit_dir(), String(SYSTEMD_UNIT_DIR))
    assert_equal(placement.roots.packages().dir(), rig.packages_dir)
    assert_equal(placement.fs.host_path("/../b"), "/b")
    _ = rig^


# Proves the units port runs `systemctl` through the runner it was given, each command bounded by `SYSTEMCTL_DEADLINE_MS`, and that
# the port's copy shares the runner: `daemon-reload` is one command `systemctl daemon-reload` seen by the runner of the test.
# Catches a units port that runs another program or no deadline.
def test_the_units_port_runs_systemctl_through_the_runner() raises:
    var rig = PlainRig.new("ports-systemd-units", NoHook())
    var systemctl = FakeCommandRunner()
    systemctl.then(_ok())
    var ports = _ports(rig, systemctl)
    ports.units_port().daemon_reload()
    var calls = systemctl.calls()
    assert_equal(len(calls), 1)
    assert_equal(String(" ").join(calls[0].argv), "systemctl daemon-reload")
    assert_equal(calls[0].deadline_ms, SYSTEMCTL_DEADLINE_MS)
    _ = rig^


# Proves the packages port is the source of a host that fetches no package this way: every fetch is refused with "no package
# source". Catches a packages port that fetches.
def test_the_packages_port_refuses_every_fetch() raises:
    var rig = PlainRig.new("ports-systemd-packages", NoHook())
    var ports = _ports(rig, FakeCommandRunner())
    var entry = Target("apt", List[Location](), String(), UInt64(0), None, None, None, None)
    var service = ServiceName.parse("web")
    var refused = Optional[String]()
    try:
        _ = ports.packages_port().pinned(service, entry)
    except e:
        refused = Optional[String](String(e))
    assert_true(Bool(refused), "the fetch is refused")
    assert_equal(refused.value(), "the package could not be had: no package source")
    _ = rig^


# Proves the prune port is the host's prune, which deletes versions (it is not the prune that keeps all), and the lock point is the
# one where nothing happens: its call returns with no effect. Catches a prune port that keeps every version.
def test_the_prune_and_lock_point_ports_are_the_hosts() raises:
    var rig = PlainRig.new("ports-systemd-prune", NoHook())
    var ports = _ports(rig, FakeCommandRunner())
    assert_false(ports.prune_port().keep_all)
    ports.lock_point_port().after_switch_before_prune()
    _ = rig^


# Proves the observer port watches the daemon's own service where the host keeps it: the executables it expects are the sealed ones
# of the settings' packages directory, for the daemon of the given version, and the daemon's binary directory is the one below the
# settings' state directory. Catches an observer over another packages directory or one that confirms the daemon's own version
# against nowhere.
def test_the_observer_port_expects_the_packages_and_the_binary_directory() raises:
    var rig = PlainRig.new("ports-systemd-observer", NoHook())
    var settings = rig.settings()
    var ports = _ports(rig, FakeCommandRunner())
    var observer = ports.observer_port()
    assert_equal(observer.expected.packages, settings.packages_dir)
    assert_true(Bool(observer.expected.binaries), "the daemon's binary directory is given")
    assert_equal(observer.expected.binaries.value(), binary_dir(settings.state_dir))
    _ = rig^


# Proves the dead-man port is the poll `DEADMAN_POLL_SECS`, not none. Catches a dead-man that never looks at a step.
def test_the_deadman_port_polls_every_poll_secs() raises:
    var rig = PlainRig.new("ports-systemd-deadman", NoHook())
    var ports = _ports(rig, FakeCommandRunner())
    assert_true(Bool(ports.deadman_port()), "the dead-man is on")
    assert_equal(ports.deadman_port().value(), DEADMAN_POLL_SECS)
    _ = rig^


# Proves the announcement and repository ports are what `host_parts` gave: the installers and the family, and the repository ports
# with the lock wait and the packages directory they were made with. Catches an announcement or repository port that is made
# afresh instead of the host's.
def test_the_announcement_and_repository_ports_are_the_hosts_parts() raises:
    var rig = PlainRig.new("ports-systemd-parts", NoHook())
    var ports = _ports(rig, FakeCommandRunner())
    var announcement = ports.announcement_port()
    var names = announcement.names()
    assert_equal(len(names), 1)
    assert_equal(names[0], "apt")
    assert_true(Bool(announcement.family), "the family is given")
    assert_true(announcement.family.value() == Family.DEB)
    var repository = ports.repository_port()
    assert_equal(repository.lock_wait_secs, LOCK_WAIT_SECS)
    assert_equal(repository.packages_dir, rig.packages_dir)
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
