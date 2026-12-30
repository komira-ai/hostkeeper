# =============================================================================
# linux_kinds.mojo -- the `linux` and `reboot` kinds of the maintenance hook on a Linux host, under systemd or OpenRC.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_linux/kinds.rs lines 136-302 (`upgrader_under`, `scope_of`, `LinuxKind`,
# `RebootKind`; `RebootCheck` is reboot_check.mojo). `LinuxKind.cutover` runs in this order, and a failure runs nothing after it: the
# run's scope (`REASON_SCOPE_INVALID` unless security or all), the host's upgrader (`REASON_NO_PACKAGE_MANAGER`), the own packages
# (`REASON_OWN_PACKAGES_UNREADABLE`, "own packages: <why>"), the upgrade, then the reboot check: `Cutover.reboot_needed()` when the
# host needs a reboot, else `Cutover.applied(<running kernel>)`. `after_reboot` is the running kernel. `prepare` is the stage's `run`;
# `verify` of both kinds is `Unsupported` (on a host the hook checks them with `LinuxCheck`). `RebootKind` installs nothing: `prepare`
# succeeds, `cutover` always needs a reboot, `after_reboot` is the running kernel.
#
# Deviations from the Rust:
#   * `Option<Box<dyn Upgrader>>` is `Optional[U]`, and the hook-side `upgrader_under` gives `Optional[HostUpgrader]`, a struct over
#     the three upgraders chosen by an Int tag (`APT`, `DNF`, `APK`: apt-get first, then dnf, then apk, as the look picks its
#     collector); `HostUpgrader` is generic over the runner of its three upgraders so that its three arms run over a fake in a test,
#     and its parameter defaults to the host's `ProcessToolRunner`;
#   * `Box<dyn OwnPackages>`, the check's runners and the stage are type parameters; the Rust `Option<Stage>` None is `NoStage`;
#   * `restart` answers False, the Rust default (the host's rebooter reboots);
#   * `LinuxKind::at_host` is `linux_kind_at_host` and takes the stage (`Stage` is above this module).
# =============================================================================

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError, MaintenanceKind, PrepareStage, Unsupported
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams
from hostkeeper_daemon_maintenance.linux import (
    REASON_NO_PACKAGE_MANAGER,
    REASON_OWN_PACKAGES_UNREADABLE,
    REASON_SCOPE_INVALID,
    Upgrade,
    Upgrader,
)
from hostkeeper_daemon_maintenance.linux_apk import ApkUpgrade, apk_at_host
from hostkeeper_daemon_maintenance.linux_apt import AptUpgrade, apt_at_host
from hostkeeper_daemon_maintenance.linux_dnf import DnfUpgrade, dnf_at_host
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apk import APK
from hostkeeper_daemon_maintenance.look_apt import APT_GET
from hostkeeper_daemon_maintenance.look_dnf import DNF
from hostkeeper_daemon_maintenance.own import OwnPackages
from hostkeeper_daemon_maintenance.reboot_check import RebootCheck, reboot_check_at_host
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner

comptime SCOPE_DETAIL: String = "linux_scope is not security or all"
"""The detail of a `linux` kind whose run gives no scope it knows."""

comptime NO_PACKAGE_MANAGER_DETAIL: String = "the host has none of apt-get, dnf and apk"
"""The detail of a host with no package manager."""


def scope_of(wire: Int) raises KindError -> LinuxScope:
    """The scope a run's `linux_scope` names: 1 is security, 2 is all; 0 and any other number are refused."""
    if wire == 1:
        return LinuxScope(LinuxScope.SECURITY)
    if wire == 2:
        return LinuxScope(LinuxScope.ALL)
    raise KindError.failed(String(REASON_SCOPE_INVALID), String(SCOPE_DETAIL))


struct HostUpgrader[T: ToolRunner = ProcessToolRunner](Upgrader, Copyable, Movable):
    """The upgrader of the host's package manager: one of the three, chosen by `kind`."""

    comptime APT: Int = 0
    """`apt-get`."""
    comptime DNF: Int = 1
    """`dnf`."""
    comptime APK: Int = 2
    """`apk`."""

    var kind: Int
    var apt: AptUpgrade[Self.T]
    var dnf: DnfUpgrade[Self.T]
    var apk: ApkUpgrade[Self.T]

    def __init__(
        out self,
        kind: Int,
        var apt: AptUpgrade[Self.T],
        var dnf: DnfUpgrade[Self.T],
        var apk: ApkUpgrade[Self.T],
    ):
        self.kind = kind
        self.apt = apt^
        self.dnf = dnf^
        self.apk = apk^

    def name(self) -> String:
        """The chosen one's name."""
        if self.kind == Self.APT:
            return self.apt.name()
        if self.kind == Self.DNF:
            return self.dnf.name()
        return self.apk.name()

    def upgrade(self, upgrade: Upgrade) raises KindError:
        """The chosen one's upgrade."""
        if self.kind == Self.APT:
            self.apt.upgrade(upgrade)
        elif self.kind == Self.DNF:
            self.dnf.upgrade(upgrade)
        else:
            self.apk.upgrade(upgrade)


def upgrader_under(root: HostRoot, lock_wait_secs: UInt64) -> Optional[HostUpgrader[ProcessToolRunner]]:
    """The upgrader of the package manager whose program is a file under `root`: `apt-get`, else `dnf`, else `apk`, in the order the
    maintenance look picks its collector; none when the host has none of them."""
    var kind: Int
    if root.is_file(APT_GET):
        kind = HostUpgrader.APT
    elif root.is_file(DNF):
        kind = HostUpgrader.DNF
    elif root.is_file(APK):
        kind = HostUpgrader.APK
    else:
        return Optional[HostUpgrader[ProcessToolRunner]]()
    return Optional[HostUpgrader[ProcessToolRunner]](
        HostUpgrader[ProcessToolRunner](
            kind, apt_at_host(lock_wait_secs), dnf_at_host(lock_wait_secs), apk_at_host(lock_wait_secs)
        )
    )


struct NoStage(PrepareStage, Copyable, Movable):
    """The stage of a kind given none (the Rust `None`): its `run` is `Unsupported`."""

    def __init__(out self):
        pass

    def run(self, params: MaintainParams) raises KindError:
        raise KindError.unsupported(Kind.linux())


def _own_names[O: OwnPackages](own: O) raises KindError -> List[String]:
    """The packages hostkeeper installs; `REASON_OWN_PACKAGES_UNREADABLE` when they could not be read."""
    try:
        return own.names()
    except why:
        raise KindError.failed(String(REASON_OWN_PACKAGES_UNREADABLE), "own packages: " + why)


struct LinuxKind[U: Upgrader, O: OwnPackages, H: ToolRunner, N: ToolRunner, S: PrepareStage](
    MaintenanceKind, Copyable, Movable
):
    """The `linux` kind: its stage, the install of the host's package manager, then the question whether the host needs a
    reboot."""

    var upgrader: Optional[Self.U]
    """The host's package manager; none for a host with none."""
    var own: Self.O
    """The packages hostkeeper installs, which an install leaves where they are."""
    var check: RebootCheck[Self.H, Self.N]
    """What the host says about its reboot and its kernel."""
    var stage: Self.S
    """The `prepare` of the kind."""

    def __init__(
        out self,
        var upgrader: Optional[Self.U],
        var own: Self.O,
        var check: RebootCheck[Self.H, Self.N],
        var stage: Self.S,
    ):
        self.upgrader = upgrader^
        self.own = own^
        self.check = check^
        self.stage = stage^

    def prepare(self, params: MaintainParams) raises KindError:
        """The stage's `run`: the free space checked, then a download alone; `Unsupported` for a kind given `NoStage`."""
        self.stage.run(params)

    def cutover(self, params: MaintainParams) raises KindError -> Cutover:
        """Installs the updates of the run's `linux_scope`, then answers `Cutover.reboot_needed()` when the host needs a reboot and
        `Cutover.applied` with the running kernel when it does not. `REASON_SCOPE_INVALID` for a scope that is not security or all;
        `REASON_NO_PACKAGE_MANAGER` for a host with none; `REASON_OWN_PACKAGES_UNREADABLE` when hostkeeper's packages could not be
        read; the upgrader's failure; the reboot check's."""
        var scope = scope_of(params.maintain().linux_scope.value)
        if not self.upgrader:
            raise KindError.failed(String(REASON_NO_PACKAGE_MANAGER), String(NO_PACKAGE_MANAGER_DETAIL))
        var own_packages = _own_names(self.own)
        self.upgrader.value().upgrade(Upgrade(scope, own_packages^))
        if self.check.needed():
            return Cutover.reboot_needed()
        return Cutover.applied(self.check.running())

    def restart(self, params: MaintainParams) raises KindError -> Bool:
        """The kind has no restart of its own: the host's rebooter reboots."""
        return False

    def after_reboot(self, params: MaintainParams) raises KindError -> String:
        """The kernel the host runs after the reboot."""
        return self.check.running()

    def verify(self, params: MaintainParams) raises KindError:
        """Not written here: `Unsupported`. On a host the hook checks the kind with `LinuxCheck` instead."""
        Unsupported(Kind.linux()).verify(params)


struct RebootKind[H: ToolRunner, N: ToolRunner](MaintenanceKind, Copyable, Movable):
    """The `reboot` kind: a reboot and nothing installed."""

    var check: RebootCheck[Self.H, Self.N]
    """Asked for the kernel the host runs after the reboot."""

    def __init__(out self, var check: RebootCheck[Self.H, Self.N]):
        self.check = check^

    def prepare(self, params: MaintainParams) raises KindError:
        """Succeeds; no program is run and nothing is read: a restart has nothing to stage."""
        pass

    def cutover(self, params: MaintainParams) raises KindError -> Cutover:
        """Always `Cutover.reboot_needed()`; no program is run."""
        return Cutover.reboot_needed()

    def restart(self, params: MaintainParams) raises KindError -> Bool:
        """The kind has no restart of its own: the host's rebooter reboots."""
        return False

    def after_reboot(self, params: MaintainParams) raises KindError -> String:
        """The kernel the host runs after the reboot."""
        return self.check.running()

    def verify(self, params: MaintainParams) raises KindError:
        """Not written here: `Unsupported`. On a host the hook checks the kind with `LinuxCheck` instead."""
        Unsupported(Kind.reboot()).verify(params)


def linux_kind_unstaged[
    U: Upgrader, O: OwnPackages, H: ToolRunner, N: ToolRunner
](var upgrader: Optional[U], var own: O, var check: RebootCheck[H, N]) -> LinuxKind[U, O, H, N, NoStage]:
    """The kind installing with `upgrader` (none for a host with no package manager), leaving the packages `own` names where they
    are, asking `check` after the install, and given no stage."""
    return LinuxKind[U, O, H, N, NoStage](upgrader^, own^, check^, NoStage())


def linux_kind_at_host[
    O: OwnPackages, S: PrepareStage
](lock_wait_secs: UInt64, var own: O, var stage: S) -> LinuxKind[
    HostUpgrader[ProcessToolRunner], O, ProcessToolRunner, ProcessToolRunner, S
]:
    """The kind of this host: the package manager it has (`upgrader_under` its own files), waiting up to `lock_wait_secs` for the
    package manager's lock, its own reboot check, and the `stage` it is given."""
    return LinuxKind[HostUpgrader[ProcessToolRunner], O, ProcessToolRunner, ProcessToolRunner, S](
        upgrader_under(HostRoot.host(), lock_wait_secs), own^, reboot_check_at_host(), stage^
    )


def reboot_kind_at_host() -> RebootKind[ProcessToolRunner, ProcessToolRunner]:
    """The `reboot` kind of this host."""
    return RebootKind[ProcessToolRunner, ProcessToolRunner](reboot_check_at_host())
