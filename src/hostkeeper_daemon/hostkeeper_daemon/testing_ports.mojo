# =============================================================================
# testing_ports.mojo -- the ports of the daemon's tests.
# =============================================================================
#
# The port of the `Ports` a test rig makes (`Rig::ports` of tests/support/mod.rs) and of `testing::repository_ports`: the bundle
# of ports the daemon runs on in a test. The step launcher plays a script (`ScriptedLauncher`), the clock moves only when told
# (`TestClock`), the placement goes through a `FaultFs` over the rig's scratch directory and its placed log, the service manager
# is a `FakeUnitControl`, the package source is a `FakePackages`, the prune is a `TestPrune` (nothing, the host's, or a
# recording one), the force lock point a `TestLockPoint`, and the observer's four ports are the fakes of `hostkeeper_observe`.
#
# A port value is a handle (copies share state through `ArcPointer`), so a test that keeps a copy of the launcher, the clock or
# the units of the rig scripts them and reads what they saw, and the daemon runs on the bundle's own copies. Rust's
# `Ports { x: ..., ..rig.ports() }` is `var ports = rig.ports()` and `ports.x = ...`: every field is public and a test sets the
# ones it changes.
#
# Deviations from the Rust:
#   * `Ports` (a struct of `Arc<dyn Trait>`) is `TestPorts[H]`, generic over the launcher's hook alone: the filesystem is always a
#     `FaultFs` (a never-failing one when the test does not fail it) and the prune always a `TestPrune`, so every daemon of a test
#     is one type, `Daemon[TestPorts[H]]`.
#   * `repository_ports` gives the owner of `root` to what is staged (the test's own user), as the Rust function does; a root
#     that cannot be read leaves root as the owner.
# =============================================================================

from hostkeeper_install.announce import Announcement
from hostkeeper_install.repository_config import Repositories
from hostkeeper_install.version_fs import Owner
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.observer import Observer
from hostkeeper_placed.fakes import FakeUnitControl, FaultFs
from hostkeeper_placed.roots import Roots

from hostkeeper_daemon._sys import stat_follow
from hostkeeper_daemon.ports import DaemonPorts, Placement
from hostkeeper_daemon.repository_ports import RepositoryPorts
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_launcher import LauncherHook, ScriptedLauncher
from hostkeeper_daemon.testing_packages import FakePackages
from hostkeeper_daemon.testing_prune import TestLockPoint, TestPrune


def repository_ports(packages_dir: String, root: String, var repositories: Repositories) -> RepositoryPorts:
    """The repository installer's ports of a test host whose root is `root` and whose packages directory is `packages_dir`, with
    the repository entries `repositories`: what is staged is given to the owner of `root`, the test's own user."""
    var owner = Owner.root()
    try:
        var found = stat_follow(root)
        if found:
            owner = Owner(found.value().uid, found.value().gid)
    except:
        pass
    return RepositoryPorts(packages_dir, root, repositories^, owner)


struct TestPorts[H: LauncherHook](DaemonPorts, Copyable, Movable):
    """The ports the daemon runs on in a test."""

    comptime Launcher = ScriptedLauncher[Self.H]
    comptime Clock = TestClock
    comptime Files = FaultFs
    comptime Units = FakeUnitControl
    comptime Fetch = FakePackages
    comptime Pruner = TestPrune
    comptime Point = TestLockPoint
    comptime Manager = FakeServiceManager
    comptime Process = FakeProcessProbe
    comptime Health = FakeHealthClient
    comptime Expected = FakeExpectedExe

    var launcher: Self.Launcher
    """Plays the script of the steps."""
    var clock: Self.Clock
    """Moves only when told."""
    var fs: FaultFs
    """The filesystem the placement goes through."""
    var roots: Roots
    """The state, unit and packages directories as the host names them."""
    var units: Self.Units
    """The service manager."""
    var packages: Self.Fetch
    """The package source."""
    var prune: Self.Pruner
    """The prune after a confirmed switch."""
    var lock_point: Self.Point
    """The point of a force between its switch and its prune."""
    var observer: Observer[Self.Manager, Self.Process, Self.Health, Self.Expected]
    """Looks at how each installed service runs."""
    var poll_secs: Optional[UInt64]
    """How often each service's dead-man looks at its running step; none starts no dead-man."""
    var announcement: Announcement
    """The installers the daemon announces."""
    var repository: RepositoryPorts
    """What the repository installer works with."""

    def __init__(
        out self,
        var launcher: Self.Launcher,
        var clock: Self.Clock,
        var fs: FaultFs,
        var roots: Roots,
        var units: Self.Units,
        var packages: Self.Fetch,
        var prune: Self.Pruner,
        var lock_point: Self.Point,
        var observer: Observer[Self.Manager, Self.Process, Self.Health, Self.Expected],
        poll_secs: Optional[UInt64],
        var announcement: Announcement,
        var repository: RepositoryPorts,
    ):
        self.launcher = launcher^
        self.clock = clock^
        self.fs = fs^
        self.roots = roots^
        self.units = units^
        self.packages = packages^
        self.prune = prune^
        self.lock_point = lock_point^
        self.observer = observer^
        self.poll_secs = poll_secs
        self.announcement = announcement^
        self.repository = repository^

    def launcher_port(self) -> Self.Launcher:
        return self.launcher.copy()

    def clock_port(self) -> Self.Clock:
        return self.clock.copy()

    def placement_port(self) -> Placement[Self.Files]:
        return Placement[Self.Files](self.roots.copy(), self.fs.copy())

    def units_port(self) -> Self.Units:
        return self.units.copy()

    def packages_port(self) -> Self.Fetch:
        return self.packages.copy()

    def prune_port(self) -> Self.Pruner:
        return self.prune.copy()

    def lock_point_port(self) -> Self.Point:
        return self.lock_point.copy()

    def observer_port(self) -> Observer[Self.Manager, Self.Process, Self.Health, Self.Expected]:
        return self.observer.copy()

    def deadman_port(self) -> Optional[UInt64]:
        return self.poll_secs

    def announcement_port(self) -> Announcement:
        return self.announcement.copy()

    def repository_port(self) -> RepositoryPorts:
        return self.repository.copy()
