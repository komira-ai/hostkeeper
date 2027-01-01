# =============================================================================
# xcode_kind.mojo -- the `xcode` kind of a Mac: its stage and its apply, as one maintenance kind.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/xcode.rs (the `XcodeKind` impl of `MaintenanceKind`). `prepare` stages the
# order's Xcodes while the Mac serves (`xcode_stage`), `cutover` puts them in place, selects the default and removes the old ones
# (`xcode_apply`), `verify` checks them. Xcode needs no reboot and has no restart of its own, and there is no build to read after a
# reboot, so `after_reboot` is `Unsupported(xcode)`.
#
# Deviations from the Rust: `XcodeKind.at_host` is not ported, as the store of a host is not (see `xcode_store`): `xcode_kind_at_host` is
# the kind over `UnusableStore`, whose every fetch defers `xcode_fetch_failed`, so an Xcode that is installed or staged already is
# applied and one that must be fetched is deferred; the check of the probe's archive is `xcode_check.ArchiveCheck` over the same ports.
#
# Not ported: `at_host` over the coordinator's store.
# =============================================================================

from hostkeeper_daemon_maintenance.collect import APPLICATIONS
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError, MaintenanceKind
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams
from hostkeeper_daemon_maintenance.look_mac import FreeSpace, Statvfs
from hostkeeper_daemon_maintenance.look_plist import HostPlists, Plists
from hostkeeper_daemon_maintenance.xcode_apply import Apply
from hostkeeper_daemon_maintenance.xcode_check import ArchiveCheck
from hostkeeper_daemon_maintenance.xcode_programs import ProcessPrograms, Programs
from hostkeeper_daemon_maintenance.xcode_stage import Stage
from hostkeeper_daemon_maintenance.xcode_store import Store, UnusableStore


struct XcodeKind[S: Store, P: Programs, F: FreeSpace, L: Plists](MaintenanceKind, Copyable, Movable):
    """The `xcode` kind: its stage and its apply."""

    var stage: Stage[Self.S, Self.P, Self.F, Self.L]
    var apply: Apply[Self.P, Self.L]

    def __init__(out self, var stage: Stage[Self.S, Self.P, Self.F, Self.L], var apply: Apply[Self.P, Self.L]):
        self.stage = stage^
        self.apply = apply^

    def prepare(self, params: MaintainParams) raises KindError:
        self.stage.run(params.maintain().xcodes)

    def cutover(self, params: MaintainParams) raises KindError -> Cutover:
        return self.apply.cutover(params)

    def restart(self, params: MaintainParams) raises KindError -> Bool:
        return False

    def after_reboot(self, params: MaintainParams) raises KindError -> String:
        raise KindError.unsupported(Kind.xcode())

    def verify(self, params: MaintainParams) raises KindError:
        self.apply.verify(params)


comptime HostXcodeKind = XcodeKind[UnusableStore, ProcessPrograms, Statvfs, HostPlists]
"""The `xcode` kind of a Mac."""
comptime HostArchiveCheck = ArchiveCheck[UnusableStore, ProcessPrograms, Statvfs, HostPlists]
"""The archive check of a Mac's probe."""


def xcode_kind_at_host() -> HostXcodeKind:
    """The kind of this Mac, over the host's programs, free space and files and the store that has no client."""
    return HostXcodeKind(host_stage(), Apply[ProcessPrograms, HostPlists](ProcessPrograms(), HostPlists(HostRoot.host()), HostRoot.host()))


def host_stage() -> Stage[UnusableStore, ProcessPrograms, Statvfs, HostPlists]:
    """The stage of this Mac."""
    return Stage[UnusableStore, ProcessPrograms, Statvfs, HostPlists](
        UnusableStore(), ProcessPrograms(), Statvfs(String(APPLICATIONS)), HostPlists(HostRoot.host()), HostRoot.host()
    )


def archive_check_at_host() -> HostArchiveCheck:
    """The archive check of this Mac's probe."""
    return HostArchiveCheck(host_stage())
