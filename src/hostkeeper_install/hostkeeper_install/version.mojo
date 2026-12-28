# =============================================================================
# version.mojo -- the version directory of a package on the host (docs/design/hostkeeper-design.md, section 5.5, steps 3 and 4):
# `packages/<service>/<version>/`, sealed, in one piece or absent.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/version/mod.rs. The modules of the Rust `version` are flat files here, each named
# `version_<module>`:
#
#   * `version_fill`: `stage_filled` publishes a staging directory the caller filled: the core makes the staging directory, the
#     caller writes into it, and the core makes the tree durable, seals it and renames it into place through the `PackageFs`
#     port (`HostFs` on a host).
#   * `version_service`: `remove_orphans` removes what a crashed publish left; what every publish of a service does around the
#     version (the name check, the service directory and its lock, the check of a version that is on the host already).
#   * `version_error`: `UnpackError`, whose `reason()` says how a step record reports each failure.
#   * `version_fs`: the port (`PackageFs`, `StagedFile`) and its production implementation (`HostFs`, `Owner`, `ServiceLock`).
#   * `version_seal`, `version_publish`: the seal written through the port, and the publish of the seal and the tree.
#
# The tree digest and the seal are formats other releases read; docs/tree-digest.md describes them and the names on disk, and
# they change additively only. The tree digest is `hostkeeper_steps.artifact.tree_digest` and the seal is
# `hostkeeper_steps.seal`, so that the step runner, which checks a version before it runs anything from it, reads them with no
# dependency on this package:
#
#   packages/                            0711, root-owned: passed through by name, listed by root alone
#   packages/<service>/                  0711, the same
#   packages/<service>/<version>/        0700, the tree the caller filled, root-owned: root's alone
#   packages/<service>/<version>.seal    0400, {"schema":1,"tree_digest":..,"package_digest":..}
#   packages/<service>/.stage-<random>/  0700, a publish under way (removed when orphaned)
#   packages/<service>/current  -> <version>
#   packages/<service>/previous -> <version>
#
# What every other user may and may not do there is the layout's rule, and the reason for each mode:
#
#   * A version this package publishes is root's alone (`VERSION_MODE`): it holds the package file itself (the kept `.deb`
#     under `apt/`, the `.pkg` as `artifact`), which carries every file the package installs whatever mode the installed file
#     is given on the host, and a copy of the package's tree (`tree/`) whose modes are the package's, not those its install
#     scripts may set after. No service runs from it: the package manager installs the program at the package's own paths
#     (`/usr/...`, `/Library/...`), and the hook runs as root.
#   * The packages directory and each service directory are passed through, not read (`PACKAGES_MODE`, `SERVICE_MODE`): another
#     user can reach a name in them it already knows, and no more than that name's own mode lets it, and cannot list them (it
#     can read the links `current` and `previous`, so which versions of a service it names are not secret, and see that a name
#     it guesses is there). So a version that a service of an earlier release runs from is reachable by the service's user, and
#     nothing this package publishes is: each version, `.stage-` directory and seal in a service directory is closed by its own
#     mode (0700, 0700, 0400). An earlier release wrote seals 0444; the daemon's start closes every file in a service
#     directory to its owner.
#   * A version an earlier release unpacked from hostkeeper's own archive (`hostkeeper-archive`: a `manifest.toml` and no
#     `target.json` at its top) is the tree its service runs from, as the service's own user (its unit's `ExecStart=` names
#     `current/bin/...`), and is `ARCHIVE_VERSION_MODE`, as that release made it. The archive's unpack gave every entry 0555 or
#     0444, so no file of such a tree was ever any user's alone on the host, and no package file is kept in it. No installer
#     makes such a version any more; the daemon's start gives the ones on a host this mode.
# =============================================================================

comptime PACKAGES_MODE: Int = 0o711
"""The mode of the packages directory: passed through by every user, listed by root alone."""

comptime SERVICE_MODE: Int = 0o711
"""The mode of a service directory: passed through by every user, listed by root alone."""

comptime VERSION_MODE: Int = 0o700
"""The mode of a version directory this package publishes: root's alone."""

comptime ARCHIVE_VERSION_MODE: Int = 0o555
"""The mode of a version an earlier release unpacked from hostkeeper's own archive, which its service runs from: read and
passed through by every user, written by none."""
