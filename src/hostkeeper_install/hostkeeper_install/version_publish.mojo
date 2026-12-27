# =============================================================================
# version_publish.mojo -- the publish: the seal into place, then the tree, each durable before the next, so a version
# directory never exists without its seal.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/version/publish.rs. A seal without its version (a crash between the two renames) is
# an orphan, removed by `remove_orphans`.
#
# The tree is renamed in as the staging directory was made, mode 0700, and stays so: what is kept of a package (its file, the
# files it installs, any secret among them) is read by root alone. Root's own rename is never refused for the mode (macOS refuses
# to rename a directory its caller cannot write, even to a new name in the same parent, and 0700 is writable by its owner). The
# top directory's mode is not part of the tree digest, so the seal proves the same tree whatever mode an earlier release gave
# the directory (0555).
# =============================================================================

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.seal import Seal

from hostkeeper_install._sys import join
from hostkeeper_install.version import VERSION_MODE
from hostkeeper_install.version_error import UnpackError
from hostkeeper_install.version_fs import PackageFs
from hostkeeper_install.version_seal import placed, temporary, write


def publish[F: PackageFs](fs: F, service: String, stage: String, version: String, seal: Seal) raises UnpackError:
    """Publishes the staging directory `stage` of `service` as `version`, sealed with `seal`, in four steps.

    1. write `.<version>.seal.tmp` (mode 0400) and fsync it;
    2. rename it to `<version>.seal`; fsync the service directory;
    3. rename `stage` (mode 0700) to `<version>`; fsync the service directory;
    4. `settle` the version: mode `VERSION_MODE`, made durable.
    """
    write(fs, service, version, seal)
    try:
        fs.rename(temporary(service, version), placed(service, version))
        fs.sync_dir(service)
        fs.rename(stage, join(service, version))
        fs.sync_dir(service)
    except e:
        raise UnpackError.of_io("cannot publish the version", e)
    settle(fs, service, version)


def settle[F: PackageFs](fs: F, service: String, version: String) raises UnpackError:
    """Makes the directory of the published `version` of `service` `VERSION_MODE` and the mode durable: the last step of
    `publish`, and what a publish that finds the version already sealed for its package does when the directory has another
    mode (an earlier release's 0555), so that a crash between the rename and this step is finished by the next one."""
    var dir = join(service, version)
    try:
        fs.set_mode(dir, VERSION_MODE)
        fs.sync_dir(dir)
    except e:
        raise UnpackError.of_io("cannot close the version to other users", e)
