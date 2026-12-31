# =============================================================================
# collectors.mojo -- the collectors of a maintenance look by platform.
# =============================================================================
#
# Ports crates/hostkeeper-daemon/src/maintenance_collectors.rs (its Linux half): the collectors of a maintenance look by platform,
# each platform listing them in the order its look reads them. A Linux host, under systemd or OpenRC, reads the host's facts
# (`HostFacts`), whether it needs a reboot (`RebootNeed`) and the updates its package manager lists: apt-get when the host has it,
# else dnf, else apk; a host with none of the three has no package collector. A Mac reads six (`collectors_mac`): `macos`, `boot`,
# `mac`, `xcode`, `update-account` and `mdm`, in that order; `collectors_at_host(HOST_MACOS, ...)` gives them.
#
# Deviations from the Rust:
#   * The `Vec<Box<dyn Collector>>` is a `CollectorSet` over closed types (`LinuxCollectors`, `MacCollectors`, `HostCollectors`,
#     `NoCollectors`);
#     the `Option<Box<dyn Collector>>` of `package_manager` is the `PackageCollector` whose kind `NONE` means there is none.
#   * `at_host(PlatformKind, ..)` is `collectors_at_host(kind: Int, ..)`: the platform is the `kind` of the daemon's `PlatformKind`
#     (a type of the package above this one), mapped by the constants `HOST_LINUX`, `HOST_OPENRC` and `HOST_MACOS`.
#   * `linux_under` reads the host's own facts and reboot files under the HOST root, as the Rust does, and the package manager
#     under `root`; `linux_with` is the same over given tools, for tests and for the hook's check.
#   * The tools of the production collectors are `ProcessToolRunner.in_c_locale()`.
# =============================================================================

from hostkeeper_daemon_maintenance.collect import Collector, CollectorSet, Look, Section
from hostkeeper_daemon_maintenance.collect_listing import LockWait, LockWaiter, SleepWaiter, host_lock_wait
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.collectors_mac import HostMacCollectors, mac_at_host
from hostkeeper_daemon_maintenance.host import HostFacts, host_facts_at_host
from hostkeeper_daemon_maintenance.look_apk import APK, Apk
from hostkeeper_daemon_maintenance.look_apt import APT_GET, Apt
from hostkeeper_daemon_maintenance.look_dnf import DNF, Dnf
from hostkeeper_daemon_maintenance.reboot import RebootNeed, reboot_need_at_host
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner


comptime HOST_LINUX: Int = 0
"""The `kind` of the daemon's `PlatformKind.LINUX`."""

comptime HOST_OPENRC: Int = 1
"""The `kind` of `PlatformKind.OPENRC`."""

comptime HOST_MACOS: Int = 2
"""The `kind` of `PlatformKind.MACOS`."""


struct PackageCollector[T: ToolRunner, W: LockWaiter](Collector, Copyable, Movable):
    """The package manager's collector, a closed choice (the Rust `Option<Box<dyn Collector>>`)."""

    comptime NONE: Int = 0
    """The host has no package manager."""
    comptime APT: Int = 1
    """`apt-get`."""
    comptime DNF: Int = 2
    """`dnf`."""
    comptime APK: Int = 3
    """`apk`."""

    var kind: Int
    var tool: Self.T
    var lock: LockWait[Self.W]

    def __init__(out self, kind: Int, var tool: Self.T, var lock: LockWait[Self.W]):
        self.kind = kind
        self.tool = tool^
        self.lock = lock^

    def is_none(self) -> Bool:
        """Whether the host has no package manager."""
        return self.kind != Self.APT and self.kind != Self.DNF and self.kind != Self.APK

    def name(self) -> String:
        """`apt`, `dnf` or `apk`; empty for none."""
        if self.kind == Self.APT:
            return "apt"
        if self.kind == Self.DNF:
            return "dnf"
        if self.kind == Self.APK:
            return "apk"
        return String()

    def collect(self, look: Look) raises String -> Section:
        """The chosen collector over the tool and the lock; none is a failure."""
        if self.kind == Self.APT:
            return Apt[Self.T, Self.W](self.tool.copy(), self.lock.copy()).collect(look)
        if self.kind == Self.DNF:
            return Dnf[Self.T, Self.W](self.tool.copy(), self.lock.copy()).collect(look)
        if self.kind == Self.APK:
            return Apk[Self.T, Self.W](self.tool.copy(), self.lock.copy()).collect(look)
        raise String("no package manager")


struct LinuxCollectors[T: ToolRunner, W: LockWaiter](CollectorSet, Copyable, Movable):
    """The collectors of a Linux look: the host, the reboot, then the package manager when there is one."""

    var host: HostFacts[Self.T]
    var reboot: RebootNeed[Self.T]
    var package: PackageCollector[Self.T, Self.W]

    def __init__(
        out self,
        var host: HostFacts[Self.T],
        var reboot: RebootNeed[Self.T],
        var package: PackageCollector[Self.T, Self.W],
    ):
        self.host = host^
        self.reboot = reboot^
        self.package = package^

    def count(self) -> Int:
        """Two, or three with a package manager."""
        if self.package.is_none():
            return 2
        return 3

    def name_at(self, i: Int) -> String:
        """The name of collector `i`; empty past the end."""
        if i == 0:
            return self.host.name()
        if i == 1:
            return self.reboot.name()
        if i == 2:
            return self.package.name()
        return String()

    def collect_at(self, i: Int, look: Look) raises String -> Section:
        """Collector `i` reads the host under `look`; past the end it is `no collector <i>`."""
        if i == 0:
            return self.host.collect(look)
        if i == 1:
            return self.reboot.collect(look)
        if i == 2 and not self.package.is_none():
            return self.package.collect(look)
        raise String("no collector ") + String(i)


struct NoCollectors(CollectorSet, Copyable, Movable):
    """The empty set: a platform with no collectors, and the tests."""

    def __init__(out self):
        pass

    def count(self) -> Int:
        return 0

    def name_at(self, i: Int) -> String:
        return String()

    def collect_at(self, i: Int, look: Look) raises String -> Section:
        raise String("no collector ") + String(i)


struct HostCollectors(CollectorSet, Copyable, Movable):
    """What `collectors_at_host` gives: the Linux set of the host, the Mac's, or none."""

    var linux: Optional[LinuxCollectors[ProcessToolRunner, SleepWaiter]]
    var mac: Optional[HostMacCollectors]

    def __init__(
        out self,
        var linux: Optional[LinuxCollectors[ProcessToolRunner, SleepWaiter]],
        var mac: Optional[HostMacCollectors] = None,
    ):
        self.linux = linux^
        self.mac = mac^

    def count(self) -> Int:
        if self.linux:
            return self.linux.value().count()
        if self.mac:
            return self.mac.value().count()
        return 0

    def name_at(self, i: Int) -> String:
        if self.linux:
            return self.linux.value().name_at(i)
        if self.mac:
            return self.mac.value().name_at(i)
        return String()

    def collect_at(self, i: Int, look: Look) raises String -> Section:
        if self.linux:
            return self.linux.value().collect_at(i, look)
        if self.mac:
            return self.mac.value().collect_at(i, look)
        raise String("no collector ") + String(i)


def package_manager[
    T: ToolRunner, W: LockWaiter
](var tool: T, var lock: LockWait[W], root: HostRoot) -> PackageCollector[T, W]:
    """The package manager of a host: apt when `APT_GET` is a file under `root`, else dnf (`DNF`), else apk (`APK`), else none."""
    var kind = PackageCollector[T, W].NONE
    if root.is_file(APT_GET):
        kind = PackageCollector[T, W].APT
    elif root.is_file(DNF):
        kind = PackageCollector[T, W].DNF
    elif root.is_file(APK):
        kind = PackageCollector[T, W].APK
    return PackageCollector[T, W](kind, tool^, lock^)


def package_manager_at_host(root: HostRoot, lock_wait_secs: UInt64) -> PackageCollector[ProcessToolRunner, SleepWaiter]:
    """The package manager of the host's own programs under `root`, a held lock waited for at most `lock_wait_secs`."""
    return package_manager[ProcessToolRunner, SleepWaiter](
        ProcessToolRunner.in_c_locale(), host_lock_wait(lock_wait_secs), root
    )


def linux_with[
    T: ToolRunner, W: LockWaiter
](tool: T, waiter: W, host_root: HostRoot, root: HostRoot, lock_wait_secs: UInt64) -> LinuxCollectors[T, W]:
    """The Linux collectors over `tool`: the host's facts and the reboot need read under `host_root`, the package manager
    chosen under `root`, its lock waited for at most `lock_wait_secs` through `waiter`."""
    return LinuxCollectors[T, W](
        HostFacts[T](tool.copy(), host_root.copy()),
        RebootNeed[T](tool.copy(), tool.copy(), host_root.copy()),
        package_manager[T, W](tool.copy(), LockWait[W](waiter.copy(), lock_wait_secs), root),
    )


def linux_under(root: HostRoot, lock_wait_secs: UInt64) -> LinuxCollectors[ProcessToolRunner, SleepWaiter]:
    """The Linux collectors of the host: its own facts and reboot files, and the package manager under `root`."""
    return LinuxCollectors[ProcessToolRunner, SleepWaiter](
        host_facts_at_host(), reboot_need_at_host(), package_manager_at_host(root, lock_wait_secs)
    )


def collectors_at_host(kind: Int, lock_wait_secs: UInt64) -> HostCollectors:
    """The collectors of a host of platform `kind` (`HOST_LINUX`, `HOST_OPENRC` or `HOST_MACOS`): the Linux set of the host for
    the two Linux ones; the Mac's six for a Mac; the empty set for any other kind."""
    if kind == HOST_LINUX or kind == HOST_OPENRC:
        return HostCollectors(
            Optional[LinuxCollectors[ProcessToolRunner, SleepWaiter]](linux_under(HostRoot.host(), lock_wait_secs))
        )
    if kind == HOST_MACOS:
        return HostCollectors(Optional[LinuxCollectors[ProcessToolRunner, SleepWaiter]](), Optional[HostMacCollectors](mac_at_host()))
    return HostCollectors(Optional[LinuxCollectors[ProcessToolRunner, SleepWaiter]]())
