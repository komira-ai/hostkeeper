# =============================================================================
# version_seal.mojo -- the seal of a version: its format is `hostkeeper_steps.seal` (the step runner reads it too); this module
# writes it through the port, under its temporary name.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/version/seal.rs.
#
#   {"schema":1,"tree_digest":"<64 hex>","package_digest":"<64 hex>"}
#
# Root-owned, mode 0400, at `packages/<service>/<version>.seal`, written as `.<version>.seal.tmp` and renamed into place before
# the version directory is.
# =============================================================================

from hostkeeper_steps.seal import Seal

from hostkeeper_install._sys import join
from hostkeeper_install.version_error import UnpackError
from hostkeeper_install.version_fs import PackageFs, StagedFile


def temporary(service: String, version: String) -> String:
    """The temporary name of the seal of `version` in `service`'s directory."""
    return join(service, "." + version + ".seal.tmp")


def placed(service: String, version: String) -> String:
    """The name of the seal of `version` in `service`'s directory."""
    return join(service, version + ".seal")


def write[F: PackageFs](fs: F, service: String, version: String, seal: Seal) raises UnpackError:
    """Writes `seal` as the temporary seal of `version`, mode 0400, durably."""
    try:
        var file = fs.create_file(temporary(service, version))
        file.write(seal.to_json().as_bytes())
        file.set_mode(0o400)
        file.sync()
    except e:
        raise UnpackError.of_io("cannot write the seal", e)
