# =============================================================================
# version_service.mojo -- what every publish of `service` does around the version: the version-name check, the service
# directory and its lock, the orphans a crashed publish left, and the check of a version that is on the host already.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/version/service.rs.
# =============================================================================

from std.collections import Set

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import ServiceName
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.seal import Seal, SealError, read_seal

from hostkeeper_install._sys import join, lstat
from hostkeeper_install.version import VERSION_MODE
from hostkeeper_install.version_error import UnpackError
from hostkeeper_install.version_fs import PackageFs, ServiceLock
from hostkeeper_install.version_publish import settle
from hostkeeper_install.version_seal import placed, temporary


def check_name(layout: Layout, version: String) raises UnpackError:
    """Refuses a version name that is one of the package directory's own names, or too long."""
    try:
        layout.check_name(version)
    except refused:
        if refused.kind == IoError.INVALID_FILENAME:
            raise UnpackError.version_too_long(version)
        raise UnpackError.reserved_version(version)


def begin[F: PackageFs](service: String, fs: F) raises UnpackError -> ServiceLock:
    """The start of every publish of `service`: creates its directory when it is missing, takes its lock (held until the
    returned guard is destroyed) and removes its orphans."""
    try:
        fs.create_service(service)
    except e:
        raise UnpackError.of_io("cannot create the service directory", e)
    var guard = _lock(service, fs)
    try:
        remove_orphans_locked(service, fs)
    except e:
        _ = guard^
        raise e^
    return guard^


def clean_up[F: PackageFs](fs: F, service: String, version: String, stage: String):
    """What a failed publish removes: the staging directory, the temporary seal and a seal without its version. What a failed
    cleanup leaves, the next `remove_orphans` removes. The seal goes only when the version is known to be absent: after the
    tree's rename it is the version's."""
    try:
        fs.remove_tree(stage)
    except:
        pass
    try:
        fs.remove_tree(temporary(service, version))
    except:
        pass
    try:
        if not fs.exists(join(service, version)):
            fs.remove_tree(placed(service, version))
    except:
        pass


def _lock[F: PackageFs](service: String, fs: F) raises UnpackError -> ServiceLock:
    """The service's publish lock."""
    try:
        return fs.lock(service)
    except e:
        raise UnpackError.of_io("cannot take the lock of the service", e)


def remove_orphans[F: PackageFs](service: ServiceName, fs: F) raises UnpackError:
    """Removes what a crashed publish of `service` left in `packages/<service>`: every `.stage-*` directory, every
    `.<version>.seal.tmp`, and every `<version>.seal` with no `<version>` beside it. Nothing else is touched. A service with no
    directory has nothing to remove. It takes the service's lock, so it never removes the staging directory or the seal of a
    publish under way: while one runs, it is an `UnpackError` of kind `IO` to try again."""
    var dir = service.as_str()
    var present: Bool
    try:
        present = fs.exists(dir)
    except e:
        raise UnpackError.of_io("cannot look at the package directory", e)
    if not present:
        return
    var guard = _lock(dir, fs)
    try:
        remove_orphans_locked(dir, fs)
    except e:
        _ = guard^
        raise e^
    _ = guard^


def remove_orphans_locked[F: PackageFs](dir: String, fs: F) raises UnpackError:
    """`remove_orphans` under a lock the caller holds."""
    var names: List[String]
    try:
        names = fs.read_dir(dir)
    except e:
        raise UnpackError.of_io("cannot list the package directory", e)
    var present = Set[String]()
    for name in names:
        present.add(name.copy())
    for name in names:
        var stage = name.startswith(".stage-")
        var tmp = name.startswith(".") and name.endswith(".seal.tmp")
        var lone = name.endswith(".seal") and String(name[byte = 0 : name.byte_length() - 5]) not in present
        if stage or tmp or lone:
            try:
                fs.remove_tree(join(dir, name))
            except e:
                raise UnpackError.of_io("cannot remove an orphan", e)


def sealed[
    F: PackageFs
](layout: Layout, service: String, version: String, digest: Sha256Hex, fs: F) raises UnpackError -> Optional[Seal]:
    """The seal of `version` when it is on the host: `None` when there is no such directory, the seal when it is for the
    package digest `digest` and the tree has its digest, an error otherwise."""
    var present: Bool
    try:
        present = fs.exists(join(service, version))
    except e:
        raise UnpackError.of_io("cannot look at the version", e)
    if not present:
        return None
    var bytes: List[UInt8]
    try:
        bytes = read_seal(layout.seal_path(version))
    except e:
        if e.kind == IoError.NOT_FOUND:
            raise UnpackError.artifact_changed(version, "has no seal")
        raise UnpackError.seal_unreadable(version, String(e))
    var seal: Seal
    try:
        seal = Seal.parse(Span(bytes))
    except e:
        if e.kind == SealError.SCHEMA:
            raise UnpackError.seal_schema(version, e.found)
        raise UnpackError.seal_unreadable(version, String(e))
    if seal.package_digest() != digest.as_str():
        raise UnpackError.artifact_changed(
            version, "was sealed for the package " + seal.package_digest() + ", not " + digest.as_str()
        )
    try:
        layout.check_tree(version)
    except e:
        if e.kind == IoError.INVALID_DATA:
            raise UnpackError.artifact_changed(version, String(e))
        raise UnpackError.of_io("cannot read the version", e)
    return Optional[Seal](seal^)


def settle_if_open[F: PackageFs](fs: F, service: String, version: String, dir: String) raises UnpackError:
    """Makes the directory `dir` of `version` `VERSION_MODE` unless it is."""
    # An earlier release made a published version 0555, readable by every user; this is where a version found on the host is
    # closed to them. The mode of the version directory is not part of the tree digest, so the seal is untouched; a version
    # already closed is not written to (one that cannot be looked at is settled, and the settle says why).
    var closed = False
    try:
        var found = lstat(dir)
        closed = Bool(found) and (found.value().mode & 0o7777) == VERSION_MODE
    except:
        pass
    if not closed:
        settle(fs, service, version)


def make_seal(tree: String, package: Sha256Hex) raises UnpackError -> Seal:
    """The seal of a tree with the digest `tree` for the package digest `package`. Both are 64 lower-case hex digits
    (`read_tree`'s and `Sha256Hex`'s), so the seal is always made; the error is built eagerly so that no code path exists only
    for it."""
    var unsealable = UnpackError.io("cannot seal", IoError.other("a digest that is not 64 lower-case hex digits"))
    try:
        return Seal.new(tree, package.as_str())
    except:
        raise unsealable^
