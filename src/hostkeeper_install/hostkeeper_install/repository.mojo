# =============================================================================
# repository.mojo -- the repository installer (packages-repositories.md sections 3 to 5, packages-native.md section 10.2): a
# service's package installed from a package repository of the host's configuration with the host's package manager, one
# installer kind for every manager, whose per-manager commands are a backend. `apt` is the backend built here; a host
# announces the backend's name as its installer.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/mod.rs. The steps:
#
#   * `stage`: refuses a package another service records; finds the order's repository in the host's configuration; makes the
#     work directory see it alone; fetches and verifies the index; reads the version's stanza and checks its digest against
#     the pin and its size against `max_package_bytes`; the dependency check (under the installer lock); downloads the
#     package and hashes it against the pin; checks its control fields, extracts it with no script run, and checks that the
#     manifest's hook program, if any, is an executable file of the tree; keeps the index and the package in the version
#     directory. The network: the update and the download only.
#   * `activate`: under the installer lock: fills the work directory from the version directory, reads what is installed (a
#     version hostkeeper did not set is drift), records the version pending, installs it with no download (a downgrade for a
#     rollback, apt waiting up to `lock_wait_secs` for the package manager's lock) while the policy file
#     (`repository_policy`) keeps its scripts from starting units, checks the database shows it, holds it (tried again while
#     the lock is held, `repository_wait`), enables the `run` units that ask for it, reloads the service manager, records it
#     done. No network.
#   * `retire`: deletes a version directory that is neither `current` nor `previous`; runs no tool.
#   * `remove`: under the installer lock: releases the hold, purges the package whatever version is installed (each tried
#     again while the lock is held, for up to `lock_wait_secs`; the purge under the policy file), takes away the recorded
#     links, reloads, drops the record. No network.
#
# The version directory is the core's (packages-lifecycle.md section 6.1): `stage` writes `tree/` and the backend's directory
# (`apt/`) into the empty staging directory it is given, and the core walks, seals and publishes it, and switches `current`
# after `activate`. A rollback is `activate` of the kept previous version's directory, which fetches nothing.
#
# The modules: `repository_config` (the host's repository entries, checked at the daemon's start), `repository_outcome` (a
# step's failure), `repository_tools` (the tools behind the `Tools` port), `repository_record` (the service's `installed`
# entry, behind the `Records` port), `repository_lock` (the host-wide installer lock), `repository_tree` and
# `repository_enable` (the package's unit files, and the units' enablement), `repository_loaded` (the check that systemd loads
# the package's own unit), `repository_policy` (the `policy-rc.d` file), `repository_wait`, `repository_announce` (when a
# daemon announces a repository installer) and `repository_launcher` (the `Tools` port over the step launcher's transient
# units).
#
# Deviations from the Rust: this module holds the order, the host's directories and the values the steps answer, with the
# work directory's making (`fresh_work`), `retire` and `remove_tree` as functions; `RepositoryInstaller`, the struct of the
# steps' ports, comes with the steps (`repository_stage`, `repository_activate`, `repository_remove`). `Order.from_entry` is
# generic over `OrderBackend`, the two things of a backend it asks (its installer and its grammars), which the apt backend is.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_proto.release import Target
from hostkeeper_release.installer import Installer
from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError

from hostkeeper_install._sys import chmod_path, join, list_names, lstat, mkdir_mode, mkdir_p, rmdir, unlink
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.repository_record import RecordError


@fieldwise_init
struct Bounds(Copyable, Equatable, Movable):
    """The bounds of the installer's own steps, in seconds (the manifest's `installer_bounds`)."""

    var stage: UInt64
    """The index fetch, the download and the checks: each tool run of `stage`."""
    var activate: UInt64
    """Each tool run of `activate`."""
    var remove: UInt64
    """Each tool run of `remove`."""

    def __eq__(self, other: Self) -> Bool:
        return self.stage == other.stage and self.activate == other.activate and self.remove == other.remove

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait OrderBackend(Copyable, Deinitable, Movable):
    """What an order asks of a backend: the installer it is, and its manager's grammars of a package's name and version."""

    def installer(self) -> Installer:
        """The installer a host announces for this backend."""
        ...

    def check_names(self, package: String, version: String) -> Optional[String]:
        """The manager's own grammars of a package's name and version; the text names the field when one is refused."""
        ...


struct Order(Copyable, Equatable, Movable):
    """What an order asks of a repository installer, read from its entry."""

    var service: ServiceName
    var version: Version
    """The release's version, `desired.version`."""
    var package: String
    """The package, the manifest's `package`."""
    var package_version: String
    """The version as the package manager spells it, the entry's `package_version`."""
    var repository: String
    """The entry of the host's configuration it comes from."""
    var pin: String
    """The SHA-256 of the package file, the entry's required `digest`."""
    var run: List[String]
    """The units hostkeeper starts, stops, enables and observes; none for a package with a hook command, whose service is
    then unmonitored."""
    var hook: Optional[String]
    """The manifest's hook program, `hook.command[0]`: the absolute path the package installs it at; `None` for the built-in
    steps."""
    var bounds: Bounds
    var max_package_bytes: UInt64
    """The daemon's `max_package_bytes`."""

    def __init__(
        out self,
        var service: ServiceName,
        var version: Version,
        package: String,
        package_version: String,
        repository: String,
        pin: String,
        var run: List[String],
        var hook: Optional[String],
        bounds: Bounds,
        max_package_bytes: UInt64,
    ):
        self.service = service^
        self.version = version^
        self.package = package.copy()
        self.package_version = package_version.copy()
        self.repository = repository.copy()
        self.pin = pin.copy()
        self.run = run^
        self.hook = hook^
        self.bounds = bounds.copy()
        self.max_package_bytes = max_package_bytes

    @staticmethod
    def from_entry[
        B: OrderBackend
    ](
        backend: B,
        service: ServiceName,
        version: Version,
        entry: Target,
        max_package_bytes: UInt64,
    ) raises Failure -> Order:
        """The order of `entry` for `service` at `version`, checked against `backend`'s rules: the entry's kind
        (`judge_kind`), the pin, the backend's grammars, and the manifest rules of a repository entry
        (packages-repositories.md section 3.4, packages-native.md section 10.2: `hook.command` empty or led by an absolute
        path, no `place`, no `containers`, 1 to 64 `run` units (0 to 64 with a hook command: a config package,
        hostgroups.md section 6.1, runs none), the installer's bounds)."""
        var installer = backend.installer()
        if entry.installer != installer.as_str():
            raise Failure(
                Reason.ORDER_INVALID,
                "the entry is for " + debug_str(entry.installer) + ", not " + installer.as_str(),
            )
        judge_kind(installer, entry)
        var pin = entry.digest.copy()
        var hex = pin.byte_length() == 64
        for b in pin.as_bytes():
            var c = Int(b)
            if not ((c >= ord("0") and c <= ord("9")) or (c >= ord("a") and c <= ord("f"))):
                hex = False
        if not hex:
            raise Failure(Reason.ORDER_INVALID, "the entry's digest is not 64 lower-case hex digits")
        if not entry.manifest:
            raise Failure(Reason.MANIFEST_INVALID, "the entry has no manifest")
        ref manifest = entry.manifest.value()
        if not manifest.package:
            raise Failure(Reason.MANIFEST_INVALID, "the manifest names no package")
        var package = manifest.package.value().copy()
        var package_version = String()
        if entry.package_version:
            package_version = entry.package_version.value().copy()
        var names = backend.check_names(package, package_version)
        if names:
            raise Failure(Reason.MANIFEST_INVALID, names.value())
        var program = Optional[String]()
        if manifest.hook and len(manifest.hook.value().command) > 0:
            program = Optional[String](manifest.hook.value().command[0].copy())
        if program and not program.value().startswith("/"):
            raise Failure(
                Reason.MANIFEST_INVALID,
                "the manifest's hook.command names " + debug_str(program.value()) + ", not an absolute path",
            )
        if len(manifest.place) > 0:
            raise Failure(
                Reason.MANIFEST_INVALID, "the manifest has place entries; the package places its own files"
            )
        if len(manifest.containers) > 0:
            raise Failure(Reason.MANIFEST_INVALID, "the manifest has containers; a package runs no image")
        # A config package (hostgroups.md section 6.1) runs no unit of its own: its hook reloads or restarts the service.
        # Without a hook it would change files and restart nothing, so it needs a unit.
        var least = 1
        if program:
            least = 0
        if len(manifest.run) < least or len(manifest.run) > 64:
            var note = String()
            if len(manifest.run) == 0:
                note = " and no hook command"
            raise Failure(
                Reason.MANIFEST_INVALID,
                "the manifest has "
                + String(len(manifest.run))
                + " run units"
                + note
                + ", not "
                + String(least)
                + " to 64",
            )
        var bounded = manifest.installer_bounds.copy()
        if (
            not bounded
            or bounded.value().stage_secs == 0
            or bounded.value().activate_secs == 0
            or bounded.value().remove_secs == 0
        ):
            raise Failure(Reason.MANIFEST_INVALID, "the manifest has no installer bounds above 0")
        var repository = String()
        if entry.repository:
            repository = entry.repository.value().copy()
        return Order(
            service.copy(),
            version.copy(),
            package,
            package_version,
            repository,
            pin,
            manifest.run.copy(),
            program^,
            Bounds(bounded.value().stage_secs, bounded.value().activate_secs, bounded.value().remove_secs),
            max_package_bytes,
        )

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.hook) != Bool(other.hook):
            return False
        if self.hook and self.hook.value() != other.hook.value():
            return False
        return (
            self.service == other.service
            and self.version == other.version
            and self.package == other.package
            and self.package_version == other.package_version
            and self.repository == other.repository
            and self.pin == other.pin
            and self.run == other.run
            and self.bounds == other.bounds
            and self.max_package_bytes == other.max_package_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def judge_kind(installer: Installer, entry: Target) raises Failure:
    """The entry's shape against its installer's kind (section 2.3): an artifact installer's entry names no repository and no
    package version, and a repository installer's names no artifact (`order_invalid`); a repository installer's entry with no
    repository is one only a coordinator that dropped the field sends (`coordinator_too_old`, deferred)."""
    if not installer.is_repository():
        if entry.repository or entry.package_version:
            raise Failure(Reason.ORDER_INVALID, "an artifact entry names a repository or a package version")
        return
    if len(entry.locations) > 0 or entry.bytes != 0 or entry.attestation:
        raise Failure(Reason.ORDER_INVALID, "a repository entry names locations, bytes or an attestation")
    if not entry.repository:
        raise Failure(
            Reason.COORDINATOR_TOO_OLD,
            "a repository installer's entry has no repository: the coordinator dropped the field",
        )


struct HostDirs(Copyable, Equatable, Movable):
    """Where the installer works on the host."""

    var root: String
    """The host's root: `/` on a host, a scratch directory in a test. The units' enablement links and the `policy-rc.d` file
    are written under it."""
    var work: String
    """The work directories' parent, `/var/lib/hostkeeper/<backend>/` on a host: one directory per service, where every run
    of the package manager works."""
    var mirror: String
    """The mirrors' parent, `/var/lib/hostkeeper/mirror/` on a host: one directory per private repository, which an entry
    whose URI is `file:<mirror>/<name>` is read from."""

    def __init__(out self, root: String, work: String, mirror: String):
        self.root = root.copy()
        self.work = work.copy()
        self.mirror = mirror.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.root == other.root and self.work == other.work and self.mirror == other.mirror

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Staged(Copyable, Equatable, Movable):
    """A version `stage` made in its staging directory."""

    var hook: Bool
    """Whether the manifest names a hook program, and the package installs it as an executable regular file; without one the
    service gets the built-in steps."""

    def __eq__(self, other: Self) -> Bool:
        return self.hook == other.hook

    def __ne__(self, other: Self) -> Bool:
        return self.hook != other.hook


struct Drift(Copyable, Equatable, Movable):
    """A package found at a version hostkeeper did not set (section 4.4), as the heartbeat reports it (`ServiceBeat.drift`)."""

    var found: Optional[String]
    """The version the package manager shows; `None`: not installed."""
    var recorded: Optional[String]
    """The version the record names; `None`: no record names the package."""

    def __init__(out self, var found: Optional[String], var recorded: Optional[String]):
        self.found = found^
        self.recorded = recorded^

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.found) != Bool(other.found) or Bool(self.recorded) != Bool(other.recorded):
            return False
        if self.found and self.found.value() != other.found.value():
            return False
        if self.recorded and self.recorded.value() != other.recorded.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Activated(Copyable, Equatable, Movable):
    """How an `activate` ended."""

    var drift: Optional[Drift]
    """The drift it found and repaired: its verdict is `Succeeded`, `DRIFT_REPAIRED`."""

    def __init__(out self, var drift: Optional[Drift]):
        self.drift = drift^

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.drift) != Bool(other.drift):
            return False
        if self.drift:
            return self.drift.value() == other.drift.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Removed(Copyable, Equatable, Movable):
    """How a `remove` ended."""

    var drift: Optional[Drift]
    """The drift it found: the package was at a version the record did not name, and was purged all the same."""

    def __init__(out self, var drift: Optional[Drift]):
        self.drift = drift^

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.drift) != Bool(other.drift):
            return False
        if self.drift:
            return self.drift.value() == other.drift.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def io_failure(what: String, error: IoError) -> Failure:
    """A failure of the host's files."""
    return Failure(Reason.IO_ERROR, what + ": " + String(error))


def record_failure(error: RecordError) -> Failure:
    """A failure of the record's port."""
    return Failure(Reason.IO_ERROR, String(error))


def remove_tree(path: String) raises IoError:
    """Removes `path` and everything below it, opening read-only directories first; nothing to do when it is not there."""
    var found = lstat(path)
    if not found:
        return
    if found.value().kind != FileKind.DIRECTORY:
        unlink(path)
        return
    chmod_path(path, 0o700)
    for name in list_names(path):
        remove_tree(join(path, name))
    rmdir(path)


def fresh_work(dirs: HostDirs, service: ServiceName) raises Failure -> String:
    """The work directory of `service`, emptied and made again, mode 0700 like the work directories' parent, which is made
    0700 when it is missing and set so when it is not (an earlier release left both 0755): a download is a package's bytes,
    root's alone."""
    var work = join(dirs.work, service.as_str())
    try:
        remove_tree(work)
    except e:
        raise io_failure("the work directory", e)
    try:
        var parent = dirs.work.copy()
        var cut = parent.rfind("/").or_else(-1)
        if cut > 0:
            mkdir_p(String(parent[byte=:cut]))
        _ = mkdir_mode(parent, 0o700)
        chmod_path(parent, 0o700)
        if not mkdir_mode(work, 0o700):
            raise IoError.os(17)
        chmod_path(work, 0o700)
    except e:
        raise io_failure("the work directory", e)
    return work^


def retire(dir: String) raises Failure:
    """Deletes a version directory that is neither `current` nor `previous`, and its seal beside it; runs no tool, so the
    installed package is untouched."""
    try:
        remove_tree(dir)
    except e:
        raise io_failure("the version directory", e)
    try:
        remove_tree(dir + ".seal")
    except e:
        raise io_failure("the version's seal", e)
