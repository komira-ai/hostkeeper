# =============================================================================
# repository_stage.mojo -- `stage` of the repository installer (packages-repositories.md section 4.3, packages-native.md
# section 10.2): every check before the next reads a byte, and nothing outside the work directory and the staging directory is
# written. The one rule on the package's files is that the hook program the manifest names is an executable regular file of
# it.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/stage.rs. `pin_of` is the steps up to the stanza: the SHA-256 the
# signed index gives for the order's package version, with the order's pin ignored, nothing downloaded.
#
# Deviations from the Rust: the steps are free functions of `Ports` (`repository_wait`); what the Rust `Indexed` holds (the
# entry, whether it is mirrored, the work directory, the architecture, the stanza) is the struct `Indexed`; the SHA-256 of a
# file is read a piece at a time with komira's `Sha256`.
# =============================================================================

from crypto import Sha256, hex_lower_array_32
from libc.at_calls import OpenFlags
from libc.path_calls import FileKind

from hostkeeper_config import debug_str
from hostkeeper_config.names import ServiceName
from hostkeeper_steps._sys import IoError

from hostkeeper_install.program import check as check_program
from hostkeeper_install._sys import chmod_path, join, lchown, list_names, lstat, mkdir_mode, open_path, read_up_to, unlink
from hostkeeper_install.apt import Apt
from hostkeeper_install.repository import Order, Staged, fresh_work, io_failure
from hostkeeper_install.repository_backend import Stanza
from hostkeeper_install.repository_config import Repository
from hostkeeper_install.repository_lock import Held
from hostkeeper_install.repository_mirror import Mirror, mirrored_name
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.repository_record import Records, RecordError
from hostkeeper_install.repository_tools import Pause, Tools
from hostkeeper_install.repository_wait import Ports

comptime TREE = "tree"
"""The directory of the staged tree."""

comptime _PIECE: UInt64 = 65536
"""How many bytes the hash of a file takes at a time."""


def file_sha256(path: String) raises IoError -> String:
    """The SHA-256 of the file at `path`, lower-case hex."""
    var fd = open_path(path, OpenFlags.READ_ONLY)
    var hasher = Sha256()
    while True:
        var piece = read_up_to(fd, _PIECE)
        if len(piece) == 0:
            break
        hasher.update(Span(piece))
    var digest = Array[UInt8, 32](fill=0)
    hasher.finalize_into(digest)
    return hex_lower_array_32(digest)


struct Indexed(Copyable, Movable):
    """What `stage` reads of the repository before it checks the stanza: the repository's entry, whether it is read from a
    mirror, the work directory with the index fetched, the host's architecture and the stanza of the order's package
    version."""

    var repository: Repository
    var mirrored: Bool
    var work: String
    var architecture: String
    var stanza: Stanza

    def __init__(
        out self, var repository: Repository, mirrored: Bool, work: String, architecture: String, var stanza: Stanza
    ):
        self.repository = repository^
        self.mirrored = mirrored
        self.work = work.copy()
        self.architecture = architecture.copy()
        self.stanza = stanza^


def _record_failure(error: RecordError) -> Failure:
    """A failure of the record's port."""
    return Failure(Reason.IO_ERROR, String(error))


def _mirrored[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], repository: Repository) raises Failure -> Bool:
    """Whether `repository` is read from the mirror: not for a public repository; for one whose URI is in the mirror root,
    the host's mirror port is the one that fills it, and a host that has none defers."""
    if not mirrored_name(repository, ports.dirs.mirror):
        return False
    if not ports.mirror:
        raise Failure(
            Reason.FETCH_FAILED,
            "the repository " + repository.name + " is read from a mirror, and this host has none",
        )
    return True


def indexed[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], order: Order) raises Failure -> Indexed:
    """The index of `order`'s repository fetched and its stanza of the order's package version read; the steps of `stage`
    that come before any check of the stanza."""
    var holder: Optional[ServiceName]
    try:
        holder = ports.records.holder(order.package, order.service)
    except e:
        raise _record_failure(e)
    if holder:
        raise Failure(
            Reason.PACKAGE_CONFLICT,
            "the package " + order.package + " is the service " + holder.value().as_str() + "'s",
        )
    var found = ports.repositories.get(order.repository)
    if not found:
        raise Failure(
            Reason.REPOSITORY_UNKNOWN,
            "the repository "
            + debug_str(order.repository)
            + " is not an entry of this host's configuration",
        )
    var repository = found.take()
    var bound = order.bounds.stage
    var apt = Apt()
    var mirrored = _mirrored(ports, repository)
    var work = fresh_work(ports.dirs, order.service)
    try:
        apt.prepare(work, repository)
    except e:
        raise io_failure("the work directory", e)
    # A mirrored repository's index files depend on the architecture, so it is asked first.
    var architecture = String()
    if mirrored:
        architecture = apt.architecture(ports.tools, bound)
        try:
            ports.mirror.value().index(repository, architecture)
        except e:
            raise e.failure()
    apt.update(ports.tools, work, bound)
    if not mirrored:
        architecture = apt.architecture(ports.tools, bound)
    var package = order.package.copy()
    var version = order.package_version.copy()
    var stanza = apt.stanza(ports.tools, work, package, version, architecture, bound)
    if not stanza:
        raise Failure(
            Reason.NOT_IN_REPOSITORY,
            "the repository "
            + order.repository
            + " lists no "
            + package
            + " "
            + version
            + " for "
            + architecture,
        )
    return Indexed(repository^, mirrored, work, architecture, stanza.take())


def pin_of[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], order: Order) raises Failure -> String:
    """The SHA-256 the repository's index gives for `order`'s package version, with the pin the order carries ignored: what
    the daemon pins the version it adopts to (that version was installed before hostkeeper ordered anything, so no order pins
    it), read from the same signed index `stage` checks a pin against. Nothing is downloaded."""
    return indexed(ports, order).stanza.sha256.copy()


def stage[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], order: Order, staging: String) raises Failure -> Staged:
    """Makes `order`'s version in `staging`, an empty directory the core made: `tree/` and the backend's copy of the index and
    the package."""
    var apt = Apt()
    var bound = order.bounds.stage
    var found = indexed(ports, order)
    var package = order.package.copy()
    var version = order.package_version.copy()
    var work = found.work.copy()
    if found.stanza.sha256 != order.pin:
        raise Failure(
            Reason.PACKAGE_DIGEST_MISMATCH,
            "the index's SHA-256 of "
            + package
            + " "
            + version
            + " is "
            + found.stanza.sha256
            + ", not the order's "
            + order.pin,
        )
    if found.stanza.size > order.max_package_bytes:
        raise Failure(
            Reason.PACKAGE_TOO_LARGE,
            "the index's size of "
            + package
            + " "
            + version
            + " is "
            + String(found.stanza.size)
            + " bytes, over "
            + String(order.max_package_bytes),
        )
    var held: Held
    try:
        held = ports.lock.hold()
    except e:
        raise io_failure("the installer lock", e)
    apt.simulate(ports.tools, work, package, version, bound)
    _ = held^
    if found.mirrored:
        if not found.stanza.filename:
            raise Failure(
                Reason.MANIFEST_INVALID,
                "the index's stanza of " + package + " " + version + " has no Filename",
            )
        try:
            ports.mirror.value().pool(
                found.repository, found.stanza.filename.value(), found.stanza.sha256, found.stanza.size
            )
        except e:
            raise e.failure()
    var file = apt.download(ports.tools, work, package, version, bound)
    var digest: String
    try:
        digest = file_sha256(file)
    except e:
        raise io_failure("the downloaded package", e)
    if digest != order.pin:
        raise Failure(
            Reason.STORE_DIGEST_MISMATCH,
            "the downloaded "
            + package
            + " "
            + version
            + " has the SHA-256 "
            + digest
            + ", not the pin "
            + order.pin,
        )
    var fields = apt.fields(ports.tools, file, bound)
    var identity = (
        fields.package == package
        and fields.version == version
        and (fields.architecture == found.architecture or fields.architecture == "all")
    )
    if not identity:
        raise Failure(
            Reason.MANIFEST_INVALID,
            "the package is "
            + fields.package
            + " "
            + fields.version
            + " for "
            + fields.architecture
            + ", not "
            + package
            + " "
            + version
            + " for "
            + found.architecture
            + " or all",
        )
    var tree_dir = join(staging, TREE)
    var made = False
    try:
        made = mkdir_mode(tree_dir, 0o777)
    except e:
        raise io_failure("the tree", e)
    if not made:
        raise io_failure("the tree", IoError.os(17))
    apt.extract(ports.tools, file, tree_dir, bound)
    try:
        normalize(staging, tree_dir)
    except e:
        raise io_failure("the tree", e)
    var hook = False
    if order.hook:
        try:
            _ = check_program(tree_dir, order.hook.value())
        except e:
            raise Failure(Reason.MANIFEST_INVALID, "the hook program: " + String(e))
        hook = True
    var meta = join(staging, apt.meta_dir())
    try:
        apt.keep(work, file, meta, order.repository)
    except e:
        raise io_failure("the version's copy of the index", e)
    return Staged(hook)


def normalize(staging: String, tree: String) raises IoError:
    """Makes the extracted tree one the steps' trust check of the sealed tree accepts, the tree directory itself included
    (dpkg gives it the package's `./` entry): every entry that is not a link loses its setuid, setgid and group and other write
    bits; an entry another user owns than the staging directory goes to the staging directory's owner and group; and an entry
    that is neither a file, a directory nor a link (a fifo, a socket, a device) is left out of the copy, which the seal cannot
    hold. dpkg installs from the kept package, not from this copy, so nothing installed changes."""
    var owner = lstat(staging)
    if not owner:
        raise IoError.os(2)
    var uid = owner.value().uid
    var gid = owner.value().gid
    var todo = List[String]()
    todo.append(tree)
    var first = True
    while len(todo) > 0:
        var dir = todo.pop()
        var entries = List[String]()
        if first:
            entries.append(dir)
        else:
            for name in list_names(dir):
                entries.append(join(dir, name))
        first = False
        for path in entries:
            var found = lstat(path)
            if not found:
                raise IoError.os(2)
            var meta = found.value()
            if meta.kind != FileKind.SYMLINK and meta.kind != FileKind.DIRECTORY and meta.kind != FileKind.REGULAR:
                unlink(path)
                continue
            if meta.uid != uid or meta.gid != gid:
                lchown(path, uid, gid)
            if meta.kind == FileKind.SYMLINK:
                continue
            var mode = meta.mode & 0o7777
            var clean = mode & ~0o6022
            if clean != mode:
                chmod_path(path, clean)
            if meta.kind == FileKind.DIRECTORY:
                todo.append(path)
