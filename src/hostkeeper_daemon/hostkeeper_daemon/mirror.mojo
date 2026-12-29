# =============================================================================
# mirror.mojo -- the mirror of the private repositories, filled from the coordinator.
# =============================================================================
#
# The port of `CoordinatorMirror` of crates/hostkeeper-daemon/src/mirror.rs (docs/design/hostgroups.md, 6.6): the files apt
# reads of a private repository, copied from the coordinator, which reads the origin with a credential the host never holds.
# It is the `Mirror` the repository installer calls while it stages. It reads every file by `GET /repositories/<name>/dists|
# pool/<suite>/...` (`Fetch`), and keeps them under `<mirror root>/<name>/`, laid out as the origin lays them out, which the
# pushed entry's `file:<mirror root>/<name>` URI names. `<suite>` is the host's group: the one suite of the entry the host was
# sent.
#
#   * The index (`Mirror.index`). `dists/<suite>/InRelease` is read first and its `SHA256:` list parsed (`wanted`); the daemon
#     checks no signature (apt does, with the pushed keyring). Of the listed files, those under
#     `<component>/binary-<architecture>/`, `<component>/binary-all/` and `<component>/i18n/` for the entry's components are
#     read, each checked against its listed size and SHA-256, into a new directory beside the mirror (`.<name>.next`,
#     directories 0700, files 0600), which then takes the mirror's place whole (`swap`). A file that is not what the list says,
#     or is gone, means the origin published between two reads: everything is read again once, and a second time is
#     `MirrorError.unreachable`. An `InRelease` the coordinator does not have is `MirrorError.not_published`: the group's suite
#     is not published yet.
#   * The package (`Mirror.pool`). The index's `Filename`, which must be under `pool/<suite>/`, is read into the mirror (a new
#     file, then renamed), its size and SHA-256 checked against the order's pin; other bytes are `MirrorError.digest`.
#   * What stays is `mirror_index.prune`.
#
# The mirror serves a stage and nothing else: activation and rollback use the version directory's kept archives.
#
# Deviations from the Rust:
#   * The Rust sink closure is `_Writer`, a `ByteSink` that hashes and writes each chunk; the SHA-256 is incremental over the
#     chunks (komira `crypto.Sha256`).
#   * A file is made at 0600 and `fchmod`ed to 0600, as the Rust sets its permissions after `open`.
#   * `swap` is `repository_swap.swap`, which has no atomic exchange (no `renameat2` here); see its header.
#   * `over_coordinator` (the wiring of the real link) waits for H18.
#   * The Rust `Debug` of a mirror is `CoordinatorMirror.debug` (and `write_to`).
# =============================================================================

from crypto import Sha256, hex_lower_array_32
from libc.file_calls import fchmod
from libc.owned_fd import OwnedFd

from hostkeeper_config import debug_str
from hostkeeper_install.repository_config import Repository
from hostkeeper_install.repository_mirror import Mirror, MirrorError, mirrored_name
from hostkeeper_steps._sys import IoError, join, read_text, rename

from hostkeeper_daemon._sys import create_new_private, sync_fd, write_all_fd
from hostkeeper_daemon.fetch_seam import Answer, Bound, ByteSink, Fetch, GetError
from hostkeeper_daemon.mirror_index import (
    INDEX_MAX,
    INDEX_SECS,
    INRELEASE_MAX,
    INRELEASE_SECS,
    Listed,
    MIRROR_DIR_MODE,
    MIRROR_FILE_MODE,
    POOL_SECS,
    wanted,
)
from hostkeeper_daemon.repository_swap import make_dir, remove_path, swap, under


struct _Read(Copyable, Movable):
    """What reading one file came to."""

    comptime DONE: Int = 0
    """The file is at the destination: its size and SHA-256."""
    comptime ABSENT: Int = 1
    """The coordinator has no such file."""
    comptime OVER: Int = 2
    """The body is longer than the bound."""
    var kind: Int
    var size: UInt64
    var sha256: String

    def __init__(out self, kind: Int, size: UInt64, sha256: String):
        self.kind = kind
        self.size = size
        self.sha256 = sha256.copy()


struct _Pass(Copyable, Movable):
    """How one pass over the index ended: done, or the origin changed between two reads, in the way `changed` says."""

    var done: Bool
    var changed: String

    def __init__(out self, done: Bool, changed: String):
        self.done = done
        self.changed = changed.copy()


struct _Writer(ByteSink):
    """The sink of one file: counts, hashes and writes each chunk, in that order."""

    var file: OwnedFd
    var hasher: Sha256
    var size: UInt64

    def __init__(out self, var file: OwnedFd):
        self.file = file^
        self.hasher = Sha256()
        self.size = 0

    def chunk(mut self, bytes: Span[UInt8, _]) raises IoError:
        self.hasher.update(bytes)
        self.size += UInt64(len(bytes))
        write_all_fd(self.file, bytes)


def _fchmod(fd: OwnedFd, mode: Int) raises IoError:
    """Sets the permission bits of the file open as `fd` to exactly `mode`, whatever the umask."""
    try:
        fchmod(fd.raw(), mode)
    except e:
        raise IoError.os(Int(e.code))


def _remove(path: String):
    """Removes what is at `path`, and does not care that it cannot (the Rust `let _ = remove_path(..)`)."""
    try:
        remove_path(path)
    except:
        pass


def _parent(path: String) -> String:
    """The parent of the relative `path` (`Path::parent`): everything before the last `/`, empty when it has none."""
    var cut = path.rfind("/")
    if cut < 0:
        return String()
    return String(path[byte=0:cut])


def _make_dirs(base: String, relative: String) raises IoError:
    """Makes the directories of the relative path `relative` under `base`, each 0700."""
    var path = base.copy()
    for segment in relative.split("/"):
        if segment.byte_length() == 0:
            continue
        path = join(path, String(segment))
        make_dir(path, MIRROR_DIR_MODE)


struct CoordinatorMirror[F: Fetch](Mirror, Copyable, Movable, Writable):
    """The `Mirror` over the coordinator."""

    var fetch: Self.F
    """The coordinator, as the mirror reads it."""
    var root: String
    """The mirror root: one directory of the registry name under it for each private repository."""

    def __init__(out self, var root: String, var fetch: Self.F):
        """The mirror under `root`, reading through `fetch`."""
        self.root = root^
        self.fetch = fetch^

    def debug(self) -> String:
        """The Rust `Debug` of the mirror: `CoordinatorMirror { root: <root> }`."""
        return "CoordinatorMirror { root: " + self.root + " }"

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.debug())

    def _name_of(self, repository: Repository) raises MirrorError -> String:
        """The registry name of the private repository `repository` is read from: the last component of its `file:` URI, which
        must be a directory of this mirror."""
        var name = mirrored_name(repository, self.root)
        if not name:
            raise MirrorError.io(
                "the entry "
                + repository.name
                + " is read from "
                + repository.uri
                + ", which is no directory of the mirror "
                + self.root
            )
        return name.take()

    def _read(self, path: String, dest: String, bound: Bound) raises MirrorError -> _Read:
        """Reads `path` from the coordinator into the new file `dest`, mode 0600, counting the size and the SHA-256 of what
        arrived."""
        var file: OwnedFd
        try:
            file = create_new_private(dest)
            _fchmod(file, MIRROR_FILE_MODE)
        except e:
            raise MirrorError.io(dest + ": " + String(e))
        var writer = _Writer(file^)
        var got: Answer
        try:
            got = self.fetch.get(path, bound, writer)
        except e:
            if e.kind == GetError.TOO_LONG:
                return _Read(_Read.OVER, 0, String())
            if e.kind == GetError.SINK:
                raise MirrorError.io(dest + ": " + e.text)
            raise MirrorError.unreachable(path + ": " + String(e))
        if got.kind == Answer.NOT_FOUND:
            return _Read(_Read.ABSENT, 0, String())
        try:
            sync_fd(writer.file)
        except e:
            raise MirrorError.io(dest + ": " + String(e))
        var digest = Array[UInt8, 32](fill=0)
        writer.hasher.finalize_into(digest)
        return _Read(_Read.DONE, writer.size, hex_lower_array_32(digest))

    def _pass(self, repository: Repository, name: String, architecture: String) raises MirrorError -> _Pass:
        """One pass: the new directory of `repository`, filled and put in the mirror's place. What does not end in the swap
        leaves no new directory behind."""
        var next = join(self.root, "." + name + ".next")
        _remove(next)
        var result: _Pass
        try:
            result = self._fill(repository, name, architecture, next)
        except e:
            _remove(next)
            raise e^
        if not result.done:
            _remove(next)
        return result^

    def _fill(self, repository: Repository, name: String, architecture: String, next: String) raises MirrorError -> _Pass:
        """Reads the index files of `repository` into the new directory `next`, and swaps it in."""
        var dists = "dists/" + repository.suite
        var release_path = dists + "/InRelease"
        var release = join(next, release_path)
        try:
            make_dir(self.root, MIRROR_DIR_MODE)
            make_dir(next, MIRROR_DIR_MODE)
            _make_dirs(next, dists)
        except e:
            raise MirrorError.io(next + ": " + String(e))
        var first = self._read(
            "/repositories/" + name + "/" + release_path, release, Bound(INRELEASE_MAX, INRELEASE_SECS)
        )
        var text: String
        if first.kind == _Read.DONE:
            try:
                text = read_text(release)
            except e:
                raise MirrorError.io(next + ": " + String(e))
        elif first.kind == _Read.ABSENT:
            raise MirrorError.not_published(
                "the coordinator has no " + release_path + " of the repository " + name
            )
        else:
            raise MirrorError.unreachable(release_path + " is longer than " + String(INRELEASE_MAX) + " bytes")
        var listed: List[Listed]
        try:
            listed = wanted(text, repository.components, architecture)
        except why:
            raise MirrorError.unreachable(release_path + ": " + why)
        for item in listed:
            var relative = dists + "/" + item.path
            try:
                _make_dirs(next, dists + "/" + _parent(item.path))
            except e:
                raise MirrorError.io(next + ": " + String(e))
            var size = item.size
            var bound = Bound(size if size < INDEX_MAX else INDEX_MAX, INDEX_SECS)
            var read = self._read("/repositories/" + name + "/" + relative, join(next, relative), bound)
            if read.kind == _Read.DONE:
                if read.size == size and read.sha256 == item.sha256:
                    continue
                return _Pass(
                    False,
                    item.path
                    + " is "
                    + String(read.size)
                    + " bytes with the SHA-256 "
                    + read.sha256
                    + ", not the "
                    + String(size)
                    + " bytes and "
                    + item.sha256
                    + " that "
                    + release_path
                    + " lists",
                )
            if read.kind == _Read.ABSENT:
                return _Pass(False, item.path + ", which " + release_path + " lists, is gone")
            return _Pass(
                False, item.path + " is longer than the " + String(size) + " bytes " + release_path + " lists"
            )
        try:
            swap(next, join(self.root, name))
        except e:
            raise MirrorError.io(next + ": " + String(e))
        return _Pass(True, String())

    def index(self, repository: Repository, architecture: String) raises MirrorError:
        var name = self._name_of(repository)
        var changed = String()
        for _ in range(2):
            var pass_ = self._pass(repository, name, architecture)
            if pass_.done:
                return
            changed = pass_.changed.copy()
        raise MirrorError.unreachable("the repository changed while it was read, twice: " + changed)

    def pool(self, repository: Repository, filename: String, sha256: String, size: UInt64) raises MirrorError:
        var name = self._name_of(repository)
        var suite = repository.suite.copy()
        if not under(filename, "pool/" + suite + "/"):
            raise MirrorError.unreachable(
                "the index's Filename "
                + debug_str(filename)
                + " is not a path under pool/"
                + suite
                + "/"
            )
        var dir = join(self.root, name)
        var dest = join(dir, filename)
        try:
            make_dir(self.root, MIRROR_DIR_MODE)
            make_dir(dir, MIRROR_DIR_MODE)
            _make_dirs(dir, _parent(filename))
        except e:
            raise MirrorError.io(dest + ": " + String(e))
        var cut = filename.rfind("/")
        var base = filename.copy() if cut < 0 else String(filename[byte = cut + 1 :])
        var part = join(join(dir, _parent(filename)), "." + base + ".new")
        _remove(part)
        var read: _Read
        try:
            read = self._read("/repositories/" + name + "/" + filename, part, Bound(size, POOL_SECS))
        except e:
            _remove(part)
            raise e^
        if read.kind == _Read.DONE:
            if read.size == size and read.sha256 == sha256:
                try:
                    rename(part, dest)
                except e:
                    raise MirrorError.io(dest + ": " + String(e))
                return
            _remove(part)
            raise MirrorError.digest(
                filename
                + " is "
                + String(read.size)
                + " bytes with the SHA-256 "
                + read.sha256
                + ", not the "
                + String(size)
                + " bytes and "
                + sha256
                + " of the order"
            )
        _remove(part)
        if read.kind == _Read.ABSENT:
            raise MirrorError.not_published("the coordinator has no " + filename + " of the repository " + name)
        raise MirrorError.digest(filename + " is longer than the " + String(size) + " bytes of the order")
