# =============================================================================
# receipt.mojo -- what the daemon checks of the entry an order carries.
# =============================================================================
#
# The port of crates/hostkeeper-release/src/receipt.rs, in this order: the
# version (`min_hostkeeper`, read first: a daemon older than it judges nothing
# else of the manifest), then the installer the daemon lists, then the manifest
# by `check_manifest_for`. A manifest whose `min_hostkeeper` does not parse is
# `invalid`: there is no version to be too old for.
# =============================================================================

from hostkeeper_config import HostkeeperVersion, Platform, ServiceName, debug_str
from hostkeeper_proto.release import Target

from hostkeeper_release.installer import Installer
from hostkeeper_release.manifest import check_manifest_for, min_hostkeeper
from hostkeeper_release.manifest_error import ManifestError


@fieldwise_init
struct Daemon(Copyable, Movable):
    """What the daemon brings to the check: its own version and platform, and the installers it announces."""

    var platform: Platform
    """The platform the daemon was compiled for, which the coordinator picked the entry's list by."""
    var running: HostkeeperVersion
    """The running daemon's version."""
    var installers: List[Installer]
    """The installers it lists in its heartbeat."""


struct ReceiptError(Copyable, ImplicitlyCopyable, Movable, Writable):
    """Why the daemon does not take an entry."""

    comptime DAEMON_TOO_OLD: Int = 0
    """The manifest needs a newer daemon: deferred."""
    comptime INSTALLER_NOT_LISTED: Int = 1
    """The entry's installer is not one the daemon lists: deferred."""
    comptime NO_MANIFEST: Int = 2
    """The entry has no manifest: failed."""
    comptime INVALID: Int = 3
    """The manifest breaks a rule: failed."""

    var kind: Int
    """One of the kinds above."""
    var needs: HostkeeperVersion
    """The manifest's `min_hostkeeper`, for `DAEMON_TOO_OLD`."""
    var running: HostkeeperVersion
    """The running daemon's version, for `DAEMON_TOO_OLD`."""
    var installer: String
    """The entry's installer as given, for `INSTALLER_NOT_LISTED`."""
    var invalid: Optional[ManifestError]
    """The rule the manifest breaks, for `INVALID`."""

    def __init__(
        out self,
        kind: Int,
        needs: HostkeeperVersion,
        running: HostkeeperVersion,
        installer: String,
        var invalid: Optional[ManifestError],
    ):
        self.kind = kind
        self.needs = needs
        self.running = running
        self.installer = installer.copy()
        self.invalid = invalid^

    @staticmethod
    def daemon_too_old(needs: HostkeeperVersion, running: HostkeeperVersion) -> Self:
        """The manifest needs `needs`; the daemon is `running`."""
        return Self(Self.DAEMON_TOO_OLD, needs, running, "", None)

    @staticmethod
    def installer_not_listed(text: String) -> Self:
        """The entry's installer `text` is not one the daemon lists."""
        var zero = HostkeeperVersion(0, 0, 0)
        return Self(Self.INSTALLER_NOT_LISTED, zero, zero, text, None)

    @staticmethod
    def no_manifest() -> Self:
        """The entry has no manifest."""
        var zero = HostkeeperVersion(0, 0, 0)
        return Self(Self.NO_MANIFEST, zero, zero, "", None)

    @staticmethod
    def of_manifest(var e: ManifestError) -> Self:
        """The manifest breaks the rule `e`."""
        var zero = HostkeeperVersion(0, 0, 0)
        return Self(Self.INVALID, zero, zero, "", Optional[ManifestError](e^))

    def reason(self) -> String:
        """The reason token of the outcome: `daemon_too_old`, `installer_not_listed` or `manifest_invalid`."""
        if self.kind == Self.DAEMON_TOO_OLD:
            return "daemon_too_old"
        if self.kind == Self.INSTALLER_NOT_LISTED:
            return "installer_not_listed"
        return "manifest_invalid"

    def is_deferred(self) -> Bool:
        """Whether the order is deferred, to be tried again, rather than failed."""
        return self.kind == Self.DAEMON_TOO_OLD or self.kind == Self.INSTALLER_NOT_LISTED

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.DAEMON_TOO_OLD:
            writer.write(
                "the manifest needs hostkeeper ", self.needs, "; this daemon is ", self.running
            )
        elif self.kind == Self.INSTALLER_NOT_LISTED:
            writer.write(
                "the entry's installer ", debug_str(self.installer), " is not one this daemon lists"
            )
        elif self.kind == Self.NO_MANIFEST:
            writer.write("the entry has no manifest")
        else:
            writer.write(self.invalid.value())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def check_receipt(
    service: ServiceName, target: Target, daemon: Daemon
) raises ReceiptError -> Installer:
    """Checks the entry `target` of an order for `service` against `daemon`, and answers its installer."""
    if not target.manifest:
        raise ReceiptError.no_manifest()
    ref manifest = target.manifest.value()
    var needs: HostkeeperVersion
    try:
        needs = min_hostkeeper(manifest)
    except e:
        raise ReceiptError.of_manifest(e^)
    if needs > daemon.running:
        raise ReceiptError.daemon_too_old(needs, daemon.running)
    var installer = Installer.APT
    var listed = False
    try:
        installer = Installer.parse(target.installer)
        for i in range(len(daemon.installers)):
            if daemon.installers[i] == installer:
                listed = True
    except:
        listed = False
    if not listed:
        raise ReceiptError.installer_not_listed(target.installer)
    try:
        check_manifest_for(service, daemon.platform, installer, manifest)
    except e:
        raise ReceiptError.of_manifest(e^)
    return installer
