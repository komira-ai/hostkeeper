# =============================================================================
# installers.mojo -- the installer of each installed service, and the steps that run it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/installers.rs (packages.md section 5.1): the daemon finds a service's installer in
# `placed.json` (`installed`) and the steps that run it in the registry (`hostkeeper_install.installer.backend_of` for a repository
# installer); a repository installer's service (`apt`) is recorded with its package (`repository_records`).
#
# A service with no entry has no installer recorded: a package manager owns no file of it, and nothing but its package directory
# and records is to be taken away. A repository installer's steps are its backend's (`Steps.REPOSITORY`); a `macos-pkg` service's
# are the `macos-pkg` installer's (`Steps.MACOS_PKG`, the seam `macos_pkg`, whose steps a Linux daemon fails). A service recorded
# with an installer this build has no steps of (one a newer binary installed before a fallback, packages.md section 9.1) is
# refused with what is recorded: the daemon reports it and leaves it as it is.
#
# Deviations from the Rust:
#   * `Steps` is a struct with a `kind` and the backend of `REPOSITORY` (`MACOS_PKG` holds the apt backend as a placeholder, which
#     no code reads); `InstallerSteps` is another name for it. `Steps.REPOSITORY` holds a `Backend` by value, where Rust holds a
#     `&'static dyn Backend`.
#   * `steps_of(service, installer)` is the second half of `steps_for` on its own, for a caller that has read the installer.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_config.names import ServiceName
from hostkeeper_install.installer import backend_of
from hostkeeper_install.repository_backend import Backend
from hostkeeper_placed.store import PlacedRecord
from hostkeeper_release.installer import Installer


def _unknown(service: ServiceName, name: String) -> String:
    return service.as_str() + " is installed by the installer " + debug_str(name) + ", which this daemon has no steps of"


def installer_of(record: PlacedRecord, service: ServiceName) raises String -> Optional[Installer]:
    """The installer `record` holds for `service`: `None` for a service with none recorded, an error for one recorded under a
    name that is no installer."""
    var name = record.installer_of(service.as_str())
    if not name:
        return None
    try:
        return Optional[Installer](Installer.parse(name.value()))
    except:
        raise _unknown(service, name.value())


struct Steps(Copyable, Equatable, Movable):
    """The steps of an installer this daemon has."""

    comptime REPOSITORY: Int = 0
    """A repository installer, whose steps the daemon runs over its backend (`repository`)."""
    comptime MACOS_PKG: Int = 1
    """The `macos-pkg` installer, whose steps the daemon runs over its own ports (`macos_pkg`)."""

    var kind: Int
    var backend: Backend
    """`REPOSITORY`: the backend; `MACOS_PKG`: a placeholder no code reads."""

    def __init__(out self, kind: Int, var backend: Backend):
        self.kind = kind
        self.backend = backend^

    @staticmethod
    def repository(var backend: Backend) -> Self:
        """The steps of the repository installer over `backend`."""
        return Self(Self.REPOSITORY, backend^)

    @staticmethod
    def macos_pkg() -> Self:
        """The steps of the `macos-pkg` installer."""
        return Self(Self.MACOS_PKG, Backend(Backend.APT))

    def installer(self) -> Installer:
        """The installer the steps are of."""
        if self.kind == Self.REPOSITORY:
            return self.backend.installer()
        return Installer.MACOS_PKG

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        return self.kind == Self.MACOS_PKG or self.backend == other.backend

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


comptime InstallerSteps = Steps
"""The name the verbs know `Steps` by."""


def steps_of(service: ServiceName, installer: Installer) raises String -> Steps:
    """The steps of `installer`, which `service` is recorded as installed by: an error naming both for an installer this daemon
    has no steps of."""
    var backend = backend_of(installer)
    if backend:
        return Steps.repository(backend.take())
    if installer == Installer.MACOS_PKG:
        return Steps.macos_pkg()
    raise _unknown(service, installer.as_str())


def steps_for(record: PlacedRecord, service: ServiceName) raises String -> Optional[Steps]:
    """The steps of the installer `record` holds for `service` (`installer_of`): `None` for a service with no installer recorded,
    an error for one whose installer this daemon has no steps of."""
    var installer = installer_of(record, service)
    if not installer:
        return None
    return Optional[Steps](steps_of(service, installer.value()))
