# =============================================================================
# repositories.mojo -- the host's repository configuration at start, and the repository installer the daemon announces from it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/repositories.rs (packages-repositories.md sections 3.1 and 4.1).
#
# The directory of repository entries is read at the start by `hostkeeper_install.repository_config.load_with_keyrings` as
# `ROOT_UID`'s: a defect in it refuses the start (`StartError.repositories`) and a missing or empty directory is no repository.
# After the start, the repository sets the coordinator pushes replace the directory and the entries in use (`repository_push`).
# A Mac has no repository entries and never reads the directory.
#
# `capable` is the installer a host would announce were it given an entry, which a set of repositories the coordinator pushes
# may give it after the start. `announced` adds `apt` to the list when the host may run it (section 4.1: a `deb` host with apt's
# tools, apt 2.2 or later, and at least one entry), since this build registers its backend (`hostkeeper_install.registered`) and
# the order path runs it (`repository`).
#
# Deviations from the Rust:
#   * `load` takes the directory (`HostFiles.repositories`, `None` for no directory: a Mac) and not the `HostFiles`, so this
#     module imports neither `host_files` nor `cli`; and the error is a `StartError` that carries the text of its source.
#   * `ROOT_UID` is `settings.ROOT_UID` (it is imported here, not declared again); `REPOSITORIES_DIR` is re-declared as the
#     Rust re-exports it.
#   * `capable` and `announced` read the family from the announcement and take the build's installers from `registered()`.
# =============================================================================

from hostkeeper_install.announce import Announcement
from hostkeeper_install.installer import registered
from hostkeeper_install.repository_announce import announced as _with_native
from hostkeeper_install.repository_announce import capable as _capable_native
from hostkeeper_install.repository_announce import native as _native
from hostkeeper_install.repository_config import REPOSITORIES_DIR as _REPOSITORIES_DIR
from hostkeeper_install.repository_config import Repositories, load_with_keyrings
from hostkeeper_release.installer import Installer

from hostkeeper_daemon.settings import ROOT_UID
from hostkeeper_daemon.start_error import StartError

comptime REPOSITORIES_DIR = _REPOSITORIES_DIR
"""The host's repositories directory (`hostkeeper_install.repository_config.REPOSITORIES_DIR`)."""


def load(dir: Optional[String], owner_uid: UInt32) raises StartError -> Repositories:
    """The entries of the repositories directory `dir`, every file owned by `owner_uid` (the start passes `ROOT_UID`); none when
    there is no such directory (`None`: a Mac) or the directory is not there. The error names the file that breaks a rule."""
    if not dir:
        return Repositories()
    var path = dir.value().copy()
    try:
        return load_with_keyrings(path, path, owner_uid).repositories.copy()
    except e:
        raise StartError.repositories(path, String(e))


def capable(announcement: Announcement, os_root: String) -> Optional[Installer]:
    """The native repository installer the host could run once it has an entry, when the build registers it: what
    `repository_push` announces after the first set the coordinator pushes."""
    return only_registered(_capable_native(announcement.family, os_root), registered())


def only_registered(found: Optional[Installer], registered: List[Installer]) -> Optional[Installer]:
    """`found` when the build registers it (`registered` holds it); none for no installer or one the build has no backend of."""
    if not found:
        return None
    for installer in registered:
        if installer == found.value():
            return found.copy()
    return None


def announced(announcement: Announcement, os_root: String, repositories: Repositories) -> Announcement:
    """`announcement` with the host's native repository installer added when the host may run it and the build registers it."""
    var found = _native(announcement.family, os_root, repositories)
    return _with_native(announcement, found, registered())
