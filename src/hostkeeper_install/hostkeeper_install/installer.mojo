# =============================================================================
# installer.mojo -- the registry of this build's installers and the order a native installer's `stage` is given
# (packages.md section 5.1).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/installer.rs. The registry (`backend_of`) is the closed list of installers the
# daemon is built with, which no manifest can extend (section 5.1, "Why built in, and not delivered"). This build holds one:
#
#   * `apt`: the repository installer's backend (packages-repositories.md section 4). Nothing is fetched as an artifact, and
#     each step works on the version directory and the order's entry, so the daemon runs them itself.
#
# `macos-pkg` (A9) is not registered here either: its steps are neither the installers' nor a repository backend's, and the
# daemon runs them itself over its own ports.
#
# Deviations from the Rust: `REGISTERED` is the function `registered()`; `StageOrder` owns its service, version, digest and
# entry where Rust borrows them; `backend_of` answers an `Optional[Backend]`, the struct of `repository_backend`.
# =============================================================================

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_proto.release import Target
from hostkeeper_release.installer import Installer

from hostkeeper_install.repository_backend import Backend


struct StageOrder(Copyable, Movable):
    """What `stage` is given: the order's service, version and package digest, and its entry."""

    var service: ServiceName
    """The service."""
    var version: Version
    """The version."""
    var package_digest: Sha256Hex
    """The SHA-256 the package was verified to have."""
    var entry: Optional[Target]
    """The entry the order carries, already judged on receipt."""

    def __init__(
        out self,
        var service: ServiceName,
        var version: Version,
        var package_digest: Sha256Hex,
        var entry: Optional[Target] = None,
    ):
        self.service = service^
        self.version = version^
        self.package_digest = package_digest^
        self.entry = entry^


def registered() -> List[Installer]:
    """The installers this build has the backend of, in the order of their spellings."""
    var out = List[Installer]()
    out.append(Installer.APT)
    return out^


def backend_of(installer: Installer) -> Optional[Backend]:
    """The backend of the repository installer `installer`, `None` for one this build has no backend of."""
    if installer == Installer.APT:
        return Optional[Backend](Backend(Backend.APT))
    return None
