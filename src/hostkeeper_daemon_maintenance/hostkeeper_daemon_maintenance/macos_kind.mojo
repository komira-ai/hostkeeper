# =============================================================================
# macos_kind.mojo -- the `macos` kind of the maintenance hook on a Mac: its stage and its apply.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/macos.rs (docs/design/maintenance-updates.md, sections 5.2, 5.5 and 5.6).
# Its `prepare` is the stage (`macos_stage`): the free space of the data volume checked, then `softwareupdate --download` of each
# update, or `--fetch-full-installer` of a major upgrade the order allows, nothing installed. Its other steps are the apply
# (`macos_apply`), on the order's path `install` alone: `cutover` checks the update account's file and FileVault, chooses the install
# from the Mac's own listings and keeps it; the kind's own restart, which the hook runs once it recorded the reboot under way, installs
# it with the update account's password on the program's standard input, which restarts the Mac (or, with FileVault on, a minor
# update's install without `--restart` and then `fdesetup authrestart`); `after_reboot` reads the build; `verify` checks the target
# build and then removes a major upgrade's installer app.
#
# Deviations from the Rust:
#   * the stage and the apply are type parameters, not boxes: `MacosKind[T, F, I, S]` is over one tool runner `T`, the free-space
#     port `F`, the install runner `I` and the log `S`;
#   * `restart` answers `True` where the Rust answered `Some(Ok(()))`; the kind has a restart of its own and never answers `False`.
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_daemon_mac.say import Say, StderrSay

from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError, MaintenanceKind
from hostkeeper_daemon_maintenance.hook_params import MaintainParams
from hostkeeper_daemon_maintenance.look_mac import FreeSpace, Statvfs
from hostkeeper_daemon_maintenance.macos_apply import Apply, apply_at_host
from hostkeeper_daemon_maintenance.macos_installers import HostInstallers, Installers
from hostkeeper_daemon_maintenance.macos_stage import Stage, stage_at_host
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner


struct MacosKind[T: ToolRunner, F: FreeSpace, I: Installers, S: Say](MaintenanceKind, Copyable, Movable):
    """The `macos` kind: its stage and its apply."""

    var stage: Stage[Self.T, Self.F]
    var apply: Apply[Self.T, Self.I, Self.S]

    def __init__(out self, var stage: Stage[Self.T, Self.F], var apply: Apply[Self.T, Self.I, Self.S]):
        """The kind staging with `stage` and applying with `apply`."""
        self.stage = stage^
        self.apply = apply^

    def prepare(self, params: MaintainParams) raises KindError:
        self.stage.run(params)

    def cutover(self, params: MaintainParams) raises KindError -> Cutover:
        return self.apply.cutover(params)

    def restart(self, params: MaintainParams) raises KindError -> Bool:
        """Installs the plan: the kind's own restart."""
        return self.apply.install(params)

    def after_reboot(self, params: MaintainParams) raises KindError -> String:
        return self.apply.after_reboot(params)

    def verify(self, params: MaintainParams) raises KindError:
        self.apply.verify(params)


def macos_at_host_kind(run_dir: Optional[String]) -> MacosKind[ProcessToolRunner, Statvfs, HostInstallers, StderrSay]:
    """The kind of this Mac, keeping its install's plan in `run_dir`."""
    return MacosKind[ProcessToolRunner, Statvfs, HostInstallers, StderrSay](stage_at_host(), apply_at_host(run_dir))
