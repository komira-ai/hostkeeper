# =============================================================================
# test_ports_openrc_host.mojo -- the ports of an Alpine host under OpenRC (`OpenrcPorts`): built from the host's files
# (`host_ports_openrc`), and read through the accessors of the trait `DaemonPorts` the daemon is generic over: `launcher_port`,
# `clock_port`, `placement_port`, `units_port`, `packages_port`, `prune_port`, `lock_point_port`, `observer_port`,
# `deadman_port`, `announcement_port` and `repository_port`.
# =============================================================================
#
# The Rust has no test of its own for the bundle: its `Ports` is a struct whose fields the tests read, and the OpenRC adapters it
# is made of are tested in tests/openrc_adapters.rs (ported in test_openrc_adapters). Here the bundle is built the two ways the
# host builds it, `host_ports_openrc` (the platform `HostPlatform.openrc()` and `OPENRC_RUN_DIR`) and `OpenrcPorts.host_on` (the
# platform and the run directory given, so the init scripts and the supervisor's files are in the scratch directory), and each
# accessor is seen to give the port the bundle holds.
#
# Deviations from the Rust, all of the shape of the language:
#   * Both runners are fakes: `rc_service` stands for the unit control's `rc-service` commands and `status` for the observer's
#     `rc-service <service> status`; the step launcher is the host's, which makes no process until a step runs.
#   * `host_ports_openrc` is built from files that are not there (no stores file, no repositories directory, no `os-release`), as
#     test_assemble builds the Linux bundle.
#
# Not ported: none whole.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.names import ServiceName
from hostkeeper_install.announce import Announcement, Family
from hostkeeper_install.repository_config import Repositories
from hostkeeper_install.version_fs import Owner
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.ports import ActiveState, CommandOutput, UnitState
from hostkeeper_placed.roots import STATE_DIR
from hostkeeper_proto.release import Location, Target
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import mkdir_p, write_private
from hostkeeper_steps.launcher import ToolCall, ToolEnv, ToolNetwork
from hostkeeper_steps.fakes import linux_only_here

from hostkeeper_daemon.adapters import RC_SERVICE_DEADLINE_MS, host_openrc_launcher
from hostkeeper_daemon.defaults import DEADMAN_POLL_SECS
from hostkeeper_daemon.host_files import ConsoleFiles, HostFiles
from hostkeeper_daemon.host_ports import announced, host_ports_openrc
from hostkeeper_daemon.observer import SHOW_DEADLINE_MS
from hostkeeper_daemon.platform import HostPlatform
from hostkeeper_daemon.ports import HostParts
from hostkeeper_daemon.ports_openrc import OpenrcPorts
from hostkeeper_daemon.repository_ports import RepositoryPorts
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_rig import PlainRig

comptime LOCK_WAIT_SECS: UInt64 = 7
"""The seconds the repository ports of the bundle under test wait for the package manager's lock."""

comptime Ports = OpenrcPorts[FakeCommandRunner, FakeCommandRunner]
"""The ports over the two fake runners."""


# The host's files of `rig`, none of them there.
def _files(rig: PlainRig) -> HostFiles:
    return HostFiles(
        stores=rig.dir.join("stores.toml"),
        pki=rig.dir.join("pki"),
        console=Optional[ConsoleFiles](),
        repositories=Optional[String](),
        os_root=rig.dir.join("os"),
    )


# What both Linux platforms get from the host's files: the installer `apt` of a Debian host, and a lock waited for `LOCK_WAIT_SECS`.
def _parts(rig: PlainRig) -> HostParts:
    var installers = List[Installer]()
    installers.append(Installer.APT)
    var repository = RepositoryPorts(rig.packages_dir, String("/"), Repositories(), Owner.root()).with_lock_wait_secs(
        LOCK_WAIT_SECS
    )
    return HostParts(Announcement(installers^, Optional[Family](Family.DEB)), repository^)


# The ports of an OpenRC host whose init scripts are in `<rig>/init.d` and whose supervisor keeps its files in `<rig>/run`, the
# unit control over `rc_service` and the observer over `status`.
def _ports(rig: PlainRig, rc_service: FakeCommandRunner, status: FakeCommandRunner) -> Ports:
    var platform = HostPlatform.openrc()
    platform.unit_dir = rig.dir.join("init.d")
    return Ports.host_on(
        platform,
        rig.settings(),
        own_version(),
        _parts(rig),
        host_openrc_launcher(),
        rc_service.copy(),
        status.copy(),
        rig.dir.join("run"),
    )


def _ok() -> CommandOutput:
    return CommandOutput(Optional[Int32](Int32(0)), List[UInt8](), False)


# The commands `runner` was asked to run, each as its words joined by a space.
def _commands(runner: FakeCommandRunner) -> List[String]:
    var out = List[String]()
    for call in runner.calls():
        out.append(String(" ").join(call.argv))
    return out^


# Proves the bundle the host builds from its files is OpenRC's: the unit directory `/etc/init.d` and the state directory of a
# host, `rc-service` run through the first runner bounded by `RC_SERVICE_DEADLINE_MS` (`daemon_reload` runs nothing, `stop_unit`
# runs one command) and the second runner not asked; the dead-man poll, the lock wait of the settings in the repository ports, the
# announcement the host's files decide, and the observer's expected executables over the packages directory and the daemon's binary
# directory. Catches a bundle of another platform (systemd's unit directory and `systemctl`) or one that drops what the settings and
# files say.
def test_the_host_ports_are_openrc_over_the_hosts_files() raises:
    var rig = PlainRig.new("ports-openrc-host", NoHook())
    var rc = FakeCommandRunner()
    rc.then(_ok())
    var status = FakeCommandRunner()
    var settings = rig.settings()
    settings.package_lock_wait_secs = 42
    var files = _files(rig)
    var ports: Ports
    try:
        ports = host_ports_openrc(rig.daemon_config(), settings, files, own_version(), rc.copy(), status.copy())
    except e:
        raise Error("the start is refused: " + String(e))
    assert_equal(ports.roots.unit_dir(), "/etc/init.d")
    assert_equal(ports.roots.state_dir(), String(STATE_DIR))
    assert_equal(ports.roots.packages().dir(), rig.packages_dir)
    assert_true(Bool(ports.poll_secs))
    assert_equal(ports.poll_secs.value(), DEADMAN_POLL_SECS)
    assert_equal(ports.repository.lock_wait_secs, UInt64(42))
    assert_true(ports.announcement == announced(files.os_root))
    assert_equal(ports.observer.expected.packages, settings.packages_dir)
    assert_equal(ports.observer.expected.binaries.value(), binary_dir(settings.state_dir))

    ports.units.daemon_reload()
    assert_equal(len(rc.calls()), 0)
    ports.units.stop_unit("web-a")
    var calls = rc.calls()
    assert_equal(len(calls), 1)
    assert_equal(String(" ").join(calls[0].argv), "/sbin/rc-service web-a stop")
    assert_equal(calls[0].deadline_ms, RC_SERVICE_DEADLINE_MS)
    assert_equal(len(status.calls()), 0)
    _ = rig^


# Proves the launcher port is the host's OpenRC launcher, which runs no tool: a tool call is refused with the program and the
# service named, and nothing is started. Catches a launcher port that is another platform's, which would run a tool.
def test_the_launcher_port_runs_steps_and_no_tool() raises:
    var rig = PlainRig.new("ports-openrc-launcher", NoHook())
    var ports = _ports(rig, FakeCommandRunner(), FakeCommandRunner())
    var call = ToolCall(
        "web",
        "updater-tool-web-1",
        "/usr/bin/tool",
        List[String](),
        UInt64(0),
        ToolNetwork.OFFLINE,
        Optional[List[String]](),
        Optional[String](),
        List[ToolEnv](),
    )
    var refused = Optional[String]()
    try:
        _ = ports.launcher_port().run_tool(call)
    except e:
        refused = Optional[String](String(e))
    assert_true(Bool(refused), "the launcher refuses a tool")
    assert_equal(refused.value(), "the hook did not start: this launcher runs no tool, so /usr/bin/tool for web did not start")
    _ = rig^


# Proves the clock port is the kernel's monotonic clock under the system's boot id: a read through the port is not after a read
# of the bundle's own clock a moment later, and the boot id can be read. Catches a clock port that counts from zero at each call
# or that has no boot id.
def test_the_clock_port_is_the_monotonic_clock_with_a_boot_id() raises:
    if linux_only_here("the clock port with a boot id", "the boot id of an OpenRC host is the kernel's boot_id file, which a Mac has not"):
        return
    var rig = PlainRig.new("ports-openrc-clock", NoHook())
    var ports = _ports(rig, FakeCommandRunner(), FakeCommandRunner())
    var first = ports.clock_port().mono_secs()
    var second = ports.clock.mono_secs()
    assert_true(second >= first, "the clock does not run backwards: " + String(first) + " then " + String(second))
    _ = ports.clock_port().boot_id()
    _ = rig^


# Proves the placement port is where the host keeps its things, read through the real filesystem under `/`: the state directory
# `STATE_DIR`, the init script directory of the platform, the packages directory of the settings, and a path that climbs above the
# root is held at it. Catches a placement under another directory or a filesystem that is not rooted at `/`.
def test_the_placement_port_is_the_hosts_directories_under_root() raises:
    var rig = PlainRig.new("ports-openrc-placement", NoHook())
    var ports = _ports(rig, FakeCommandRunner(), FakeCommandRunner())
    var placement = ports.placement_port()
    assert_equal(placement.roots.state_dir(), String(STATE_DIR))
    assert_equal(placement.roots.unit_dir(), rig.dir.join("init.d"))
    assert_equal(placement.roots.packages().dir(), rig.packages_dir)
    assert_equal(placement.fs.host_path("/../b"), "/b")
    _ = rig^


# Proves the units port runs `rc-service` through the runner of the unit control, and that its copy shares it: a stop, a start and
# a status are the three commands the runner sees, in order, and the observer's runner is not asked. Catches a units port over the
# observer's runner or one that runs another program.
def test_the_units_port_runs_rc_service_through_the_unit_runner() raises:
    var rig = PlainRig.new("ports-openrc-units", NoHook())
    var rc = FakeCommandRunner()
    for _ in range(3):
        rc.then(_ok())
    var status = FakeCommandRunner()
    var ports = _ports(rig, rc, status)
    var units = ports.units_port()
    units.stop_unit("web-a")
    units.start_unit("web-b")
    assert_true(units.is_active("web-b"))
    var wanted = List[String]()
    wanted.append("/sbin/rc-service web-a stop")
    wanted.append("/sbin/rc-service web-b start")
    wanted.append("/sbin/rc-service web-b status")
    assert_equal(String(", ").join(_commands(rc)), String(", ").join(wanted))
    assert_equal(len(status.calls()), 0)
    _ = rig^


# Proves the packages port is the source of a host that fetches no package this way: every fetch is refused with "no package
# source". Catches a packages port that fetches.
def test_the_packages_port_refuses_every_fetch() raises:
    var rig = PlainRig.new("ports-openrc-packages", NoHook())
    var ports = _ports(rig, FakeCommandRunner(), FakeCommandRunner())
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
    var rig = PlainRig.new("ports-openrc-prune", NoHook())
    var ports = _ports(rig, FakeCommandRunner(), FakeCommandRunner())
    assert_false(ports.prune_port().keep_all)
    ports.lock_point_port().after_switch_before_prune()
    _ = rig^


# Proves the observer port asks OpenRC through the observer's own runner and looks in the platform's init script directory: a
# service with a script there is asked `rc-service <service> status` through the status runner within the observer's deadline, and
# its main process is the child the supervisor's files under the run directory name; one without a script is not found and nothing
# is run; the unit control's runner is not asked. Catches an observer over the unit control's runner or over the wrong directories.
def test_the_observer_port_reads_the_status_runner_and_the_init_scripts() raises:
    var rig = PlainRig.new("ports-openrc-observer", NoHook())
    var init = rig.dir.join("init.d")
    mkdir_p(init)
    write_private(init + "/hostkeeper", String("#!/sbin/openrc-run\n").as_bytes())
    var options = rig.dir.join("run/options/hostkeeper")
    mkdir_p(options)
    write_private(options + "/child_pid", String("4242\n").as_bytes())
    var rc = FakeCommandRunner()
    var status = FakeCommandRunner()
    status.then(_ok())
    var ports = _ports(rig, rc, status)
    var observer = ports.observer_port()
    assert_equal(
        observer.manager.unit_state("hostkeeper"),
        UnitState(ActiveState.ACTIVE, "started", Optional[UInt32](UInt32(4242)), None),
    )
    assert_equal(
        observer.manager.unit_state("web"),
        UnitState(ActiveState.NOT_FOUND, "no init script", Optional[UInt32](), None),
    )
    var calls = status.calls()
    assert_equal(len(calls), 1)
    assert_equal(String(" ").join(calls[0].argv), "/sbin/rc-service hostkeeper status")
    assert_equal(calls[0].deadline_ms, SHOW_DEADLINE_MS)
    assert_equal(len(rc.calls()), 0)
    assert_equal(observer.expected.packages, rig.settings().packages_dir)
    _ = rig^


# Proves the dead-man port is the poll `DEADMAN_POLL_SECS`, not none. Catches a dead-man that never looks at a step.
def test_the_deadman_port_polls_every_poll_secs() raises:
    var rig = PlainRig.new("ports-openrc-deadman", NoHook())
    var ports = _ports(rig, FakeCommandRunner(), FakeCommandRunner())
    assert_true(Bool(ports.deadman_port()), "the dead-man is on")
    assert_equal(ports.deadman_port().value(), DEADMAN_POLL_SECS)
    _ = rig^


# Proves the announcement and repository ports are what `host_parts` gave: the installers and the family, and the repository ports
# with the lock wait and the packages directory they were made with. Catches an announcement or repository port that is made
# afresh instead of the host's.
def test_the_announcement_and_repository_ports_are_the_hosts_parts() raises:
    var rig = PlainRig.new("ports-openrc-parts", NoHook())
    var ports = _ports(rig, FakeCommandRunner(), FakeCommandRunner())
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
