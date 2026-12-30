# =============================================================================
# rollback_floor.mojo -- the rollback of hostkeeper below an installer of what
# the host holds.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/rollback_floor.rs (packages.md
# section 9.1, "An earlier binary on a host's disk"; docs/design/packages-
# native.md, section 10.6): a release of the service `hostkeeper` older than
# the binary that runs is refused, before anything is staged or switched,
# `Failed`, `release`, `REASON_ROLLBACK_BELOW_INSTALLER`, when it is older than
# the first release that has an installer of a version the host holds, or than
# the first release that updates hostkeeper itself through a native installer,
# on a host where hostkeeper itself moved to one.
#
# The daemon knows what its disk holds: every service `placed.json` records with
# an installer other than `ARCHIVE_INSTALLER` (its `installed` entries),
# hostkeeper's own among them. The release each installer arrived in is compiled
# in (`installer_floors`); an installer with no row is one a newer binary
# installed (a fallback put this one back), and every rollback is below it.
#
# Deviations from the Rust: `INSTALLER_FLOORS` is the function
# `installer_floors()` (Mojo has no constant list); `SELF_NATIVE_FLOOR` is a
# `comptime` and also `self_native_floor()`; `{:?}` of the installer text is
# `debug_str`.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_placed.store import PlacedRecord
from hostkeeper_release.installer import ARCHIVE_INSTALLER, Installer

from hostkeeper_daemon.order_types import SELF_SERVICE

comptime REASON_ROLLBACK_BELOW_INSTALLER = "rollback_below_installer"
"""The reason of the `Failed` of a rollback of hostkeeper below an installer of what the host holds."""
comptime SELF_NATIVE_FLOOR = HostkeeperVersion(0, 1, 212)
"""The first release of hostkeeper that updates itself through a native installer: its new binary installs its own package after it
confirmed itself (docs/design/packages-native.md, sections 10.4 and 10.6). A host where hostkeeper itself runs from its native
package is never handed back to a binary before it."""


struct InstallerFloor(Copyable, Movable):
    """One row of `installer_floors`: an installer and the first release of hostkeeper whose daemon runs its steps."""

    var installer: Installer
    """The installer."""
    var floor: HostkeeperVersion
    """The first release that has it."""

    def __init__(out self, installer: Installer, floor: HostkeeperVersion):
        self.installer = installer
        self.floor = floor


def installer_floors() -> List[InstallerFloor]:
    """The first release of hostkeeper whose daemon runs the steps of each installer: a binary before it cannot stage, activate, roll
    back or remove a version of it. `ARCHIVE_INSTALLER` has none: an old record that names it holds no version this binary runs, and
    no rollback is below it."""
    var out = List[InstallerFloor]()
    out.append(InstallerFloor(Installer.APT, HostkeeperVersion(0, 1, 211)))
    out.append(InstallerFloor(Installer.MACOS_PKG, HostkeeperVersion(0, 1, 223)))
    return out^


def self_native_floor() -> HostkeeperVersion:
    """`SELF_NATIVE_FLOOR`, 0.1.212."""
    return HostkeeperVersion(0, 1, 212)


def floor_of(installer: Installer) -> Optional[HostkeeperVersion]:
    """The first release that has `installer`; `None` for an installer this binary has no row of."""
    var rows = installer_floors()
    for i in range(len(rows)):
        if rows[i].installer == installer:
            return Optional[HostkeeperVersion](rows[i].floor)
    return None


def _native_here(record: PlacedRecord) -> Bool:
    """Whether the record says hostkeeper itself runs from a native package."""
    var name = record.installer_of(SELF_SERVICE)
    if not name:
        return False
    try:
        return Installer.parse(name.value()).is_native()
    except:
        return False


def below(record: PlacedRecord, running: HostkeeperVersion, target: String) -> Optional[String]:
    """Why a release of hostkeeper is below what the host holds, in the words of the log; `None` when it is not, or when it is no
    rollback: a release that is not older than `running`, or whose version is not `major.minor.patch` (which the backward rule
    refuses on its own)."""
    var parsed: HostkeeperVersion
    try:
        parsed = HostkeeperVersion.parse(target)
    except:
        return None
    if parsed >= running:
        return None
    var native_floor = self_native_floor()
    if _native_here(record) and parsed < native_floor:
        return Optional[String](
            String(SELF_SERVICE)
            + " runs from its native package here, which no release before "
            + String(native_floor)
            + " updates; "
            + String(parsed)
            + " is older"
        )
    var services = record.installed_services()
    for i in range(len(services)):
        var service = services[i]
        var installer = record.installer_of(service).value()
        if installer == ARCHIVE_INSTALLER:
            continue
        var floor = Optional[HostkeeperVersion]()
        try:
            floor = floor_of(Installer.parse(installer))
        except:
            pass
        if floor:
            if parsed >= floor.value():
                continue
            return Optional[String](
                service
                + " is installed by "
                + installer
                + ", which no release before "
                + String(floor.value())
                + " has; "
                + String(parsed)
                + " is older"
            )
        return Optional[String](
            service
            + " is installed by "
            + debug_str(installer)
            + ", which this release has no steps of; "
            + String(parsed)
            + " is older than this release"
        )
    return None
