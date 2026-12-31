# =============================================================================
# stage.mojo -- the stage of the `linux` kind: the maintenance hook's `prepare` on a Linux host.
# =============================================================================
#
# The port of `Stage` of crates/hostkeeper-daemon/src/maintenance_hook/linux/stage.rs (lines 347-480; design: docs/design/maintenance-updates.md,
# section 5.2 step 1 and 5.7). It runs while the host still serves, so it never fills the disk and installs nothing:
#   1. the run's scope (`linux_scope`: security or all) and the host's package manager (apt-get, else dnf, else apk, as the look picks it);
#   2. the package manager's own estimate of what the scope will download, hostkeeper's own packages left out (`OwnPackages`): `stage_apt`,
#      `stage_dnf`, `stage_apk`;
#   3. the free space where the download lands (`Disk`): at least twice the download, or the stage defers `free_space_short` and downloads nothing;
#   4. the download alone: `apt-get --download-only`, `dnf upgrade --downloadonly`, `apk fetch`.
# The lock: a program that finds the package manager's lock held is run again every `LOCK_POLL_SECS` seconds (the wait made by the injected
# `LockWaiter`), for at most the hook's `--package-lock-wait-secs` per run of a program; a lock still held then defers `package_manager_busy`.
# Every failure of the stage is `KindError` deferred (exit 75).
#
# Deviations from the Rust: the four parts are type parameters (`Programs`, `Disk`, `LockWaiter`, `OwnPackages`), no `Box<dyn>`; `Stage.at_host`
# is the daemon's `hook_linux_host.stage_at_host` (it needs `Roots.linux()`, `RealFs` and `SleepWaiter` over the host); `Stage` implements
# `PrepareStage` of `hook_kind`, which `LinuxKind` holds; the order's scope is read from the `Maintain` of `MaintainParams`.
# =============================================================================

from hostkeeper_proto.agent_maintenance import LinuxScope as WireScope

from hostkeeper_daemon_maintenance.collect import Look
from hostkeeper_daemon_maintenance.collect_listing import LockWaiter
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import KindError, PrepareStage
from hostkeeper_daemon_maintenance.hook_params import MaintainParams
from hostkeeper_daemon_maintenance.linux import (
    REASON_NO_PACKAGE_MANAGER,
    REASON_OWN_PACKAGES_UNREADABLE,
    REASON_SCOPE_INVALID,
)
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.own import OwnPackages
from hostkeeper_daemon_maintenance.stage_apk import plan as apk_plan
from hostkeeper_daemon_maintenance.stage_apt import plan as apt_plan
from hostkeeper_daemon_maintenance.stage_calls import (
    Calls,
    DOWNLOAD_DEADLINE_SECS,
    Download,
    Manager,
    REASON_DOWNLOAD_FAILED,
    REASON_SPACE_SHORT,
    REASON_STAGE_DIR,
    deferred,
)
from hostkeeper_daemon_maintenance.stage_dnf import plan as dnf_plan
from hostkeeper_daemon_maintenance.stage_programs import Disk, Programs


struct Stage[P: Programs, D: Disk, W: LockWaiter, O: OwnPackages](PrepareStage, Copyable, Movable):
    """The stage of a Linux host."""

    var root: HostRoot
    var programs: Self.P
    var disk: Self.D
    var waiter: Self.W
    var own: Self.O
    var lock_wait_secs: UInt64
    """The most to wait for the package manager's lock per run of a program."""

    def __init__(
        out self,
        var root: HostRoot,
        var programs: Self.P,
        var disk: Self.D,
        var waiter: Self.W,
        var own: Self.O,
        lock_wait_secs: UInt64,
    ):
        self.root = root^
        self.programs = programs^
        self.disk = disk^
        self.waiter = waiter^
        self.own = own^
        self.lock_wait_secs = lock_wait_secs

    def run(self, params: MaintainParams) raises KindError:
        """Stages the run `params`: downloads what its scope will install when there is room for twice the download, and installs
        nothing. Every failure is a deferral: nothing the host runs was touched."""
        var scope = _scope(params.maintain().linux_scope.value)
        var found = Manager.under(self.root)
        if not found:
            raise deferred(REASON_NO_PACKAGE_MANAGER, "this host has none of apt-get, dnf and apk")
        var manager = found.value()
        var names = List[String]()
        try:
            names = self.own.names()
        except why:
            raise deferred(REASON_OWN_PACKAGES_UNREADABLE, "own packages: " + why)
        var look = Look(scope, names^)
        var calls = Calls[Self.P, Self.W](
            manager.program(), self.programs.copy(), self.waiter.copy(), self.lock_wait_secs
        )
        var planned = Optional[Download]()
        if manager.kind == Manager.APT:
            planned = apt_plan(calls, look)
        elif manager.kind == Manager.DNF:
            planned = dnf_plan(calls, look)
        else:
            planned = apk_plan(calls, look)
        if not planned:
            return
        var download = planned.take()
        self._room_for(download)
        _ = calls.command(
            download.what, download.args, manager.busy(), REASON_DOWNLOAD_FAILED, DOWNLOAD_DEADLINE_SECS
        )

    def _room_for(self, download: Download) raises KindError:
        """Makes the download's directory, and checks its filesystem has twice the download free."""
        var dir = download.dir.copy()
        try:
            self.disk.make_dir(dir)
        except why:
            raise deferred(REASON_STAGE_DIR, why)
        var free: UInt64 = 0
        try:
            free = self.disk.free_bytes(dir)
        except why:
            raise deferred(REASON_STAGE_DIR, why)
        var needed = UInt64.max if download.bytes > UInt64.max // 2 else download.bytes * 2
        if free < needed:
            raise deferred(
                REASON_SPACE_SHORT,
                dir
                + " has "
                + String(free)
                + " bytes free; the download of "
                + String(download.bytes)
                + " bytes needs "
                + String(needed),
            )


def _scope(value: Int) raises KindError -> LinuxScope:
    """The scope of an order's `linux_scope`: security or all; anything else is deferred (`linux_kinds.scope_of` fails instead)."""
    if value == WireScope.LINUX_SCOPE_SECURITY:
        return LinuxScope(LinuxScope.SECURITY)
    if value == WireScope.LINUX_SCOPE_ALL:
        return LinuxScope(LinuxScope.ALL)
    raise deferred(REASON_SCOPE_INVALID, "linux_scope " + String(value) + " is not security or all")
