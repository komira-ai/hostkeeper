# =============================================================================
# host.mojo -- the host's file system as an installer sees it: logical absolute paths (`/Library/...`, as the tools print
# them) under a root directory, which is `/` on a host and a scratch directory in a test, and the accounts a check trusts,
# which are root, `wheel` and `admin` on a Mac and the test's own on a test host.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/host.rs. Not ported: the two tests of an entry name that is not UTF-8 (Mojo's
# `String` cannot name such an entry; the walk raises for one, as komira's `list_dir` does).
#
# Deviations from the Rust: a path is a `String`; `walk` answers a list of `WalkEntry` in the byte order of the logical paths
# (the Rust `BTreeMap`'s order); `Ids.MAC` is `Ids.mac()` and `Host.mac()` as the Rust's.
# =============================================================================

from crypto import Sha256, hex_lower_array_32
from libc.path_calls import FileKind, FileStat

from hostkeeper_steps._sys import IoError

from hostkeeper_install._sys import chmod_path, join, list_entries, list_names, lstat, readlink, rmdir, unlink

comptime GID_WHEEL: Int = 0
"""`wheel`'s group id on a Mac."""
comptime GID_ADMIN: Int = 80
"""`admin`'s group id on a Mac."""
comptime _BUFFER: Int = 64 * 1024
"""How many bytes a file is hashed in at a time."""


struct Ids(Copyable, Equatable, Movable):
    """The accounts the checks know by role, as the host numbers them."""

    var root: UInt32
    """The owner every installed and staged entry must have: root, 0 on a Mac."""
    var wheel: UInt32
    """The group `wheel`."""
    var admin: UInt32
    """The group `admin`, which may write a parent directory of a payload path."""

    def __init__(out self, root: UInt32, wheel: UInt32, admin: UInt32):
        self.root = root
        self.wheel = wheel
        self.admin = admin

    @staticmethod
    def mac() -> Self:
        """A Mac's: root 0, `wheel` 0, `admin` 80."""
        return Self(UInt32(0), UInt32(GID_WHEEL), UInt32(GID_ADMIN))

    def uid(self, uid: UInt32) -> UInt32:
        """`uid` as a Mac numbers it: 0 for `root`, itself otherwise (never 0)."""
        if uid == self.root:
            return UInt32(0)
        return max(uid, UInt32(1))

    def gid(self, gid: UInt32) -> UInt32:
        """`gid` as a Mac numbers it: 0 for `wheel`, 80 for `admin`, itself otherwise (never 0 or 80)."""
        if gid == self.wheel:
            return UInt32(GID_WHEEL)
        if gid == self.admin:
            return UInt32(GID_ADMIN)
        if gid == UInt32(GID_WHEEL) or gid == UInt32(GID_ADMIN):
            return UInt32(0xFFFFFFFF)
        return gid

    def __eq__(self, other: Self) -> Bool:
        return self.root == other.root and self.wheel == other.wheel and self.admin == other.admin

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Kind(Equatable, ImplicitlyCopyable, Movable):
    """The kind of an entry, as a `Bom` and a walk name it."""

    var _value: Int

    comptime FILE = Kind(0)
    comptime DIR = Kind(1)
    comptime LINK = Kind(2)
    comptime OTHER = Kind(3)
    """A device, a fifo or a socket."""

    @staticmethod
    def of_mode(mode: Int) -> Kind:
        """The kind of `mode`'s file-type bits."""
        var bits = mode & 0o170000
        if bits == 0o100000:
            return Self.FILE
        if bits == 0o040000:
            return Self.DIR
        if bits == 0o120000:
            return Self.LINK
        return Self.OTHER

    @staticmethod
    def of_kind(kind: FileKind) -> Kind:
        """The kind of what `lstat` found."""
        if kind == FileKind.REGULAR:
            return Self.FILE
        if kind == FileKind.DIRECTORY:
            return Self.DIR
        if kind == FileKind.SYMLINK:
            return Self.LINK
        return Self.OTHER

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


@fieldwise_init
struct Meta(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """One entry: its kind, its permission bits (`0o7777`), and its owner and group as a Mac numbers them."""

    var kind: Kind
    var mode: Int
    var uid: UInt32
    var gid: UInt32

    @staticmethod
    def of(stat: FileStat, ids: Ids) -> Meta:
        """The entry's metadata, read without following a link."""
        return Meta(Kind.of_kind(stat.kind), stat.mode & 0o7777, ids.uid(stat.uid), ids.gid(stat.gid))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind and self.mode == other.mode and self.uid == other.uid and self.gid == other.gid
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct WalkEntry(Copyable, Movable):
    """An entry `walk` found: its logical path and its metadata."""

    var path: String
    var meta: Meta


def _trim_start_slashes(path: String) -> String:
    var at = 0
    var bytes = path.as_bytes()
    while at < len(bytes) and bytes[at] == UInt8(ord("/")):
        at += 1
    return String(path[byte=at:])


def parents(path: String) -> List[String]:
    """The logical directories above `path`, `/` excluded, outermost first: `/Library` and `/Library/LaunchDaemons` for
    `/Library/LaunchDaemons/x.plist`."""
    var names = List[String]()
    for part in path.split("/"):
        if part.byte_length() > 0:
            names.append(String(part))
    var out = List[String]()
    var at = String()
    for n in range(len(names) - 1):
        at += "/" + names[n]
        out.append(at.copy())
    return out^


def meta_of(real: String, ids: Ids) raises IoError -> Optional[Meta]:
    """The metadata of `real`, without following a link; `None` when nothing is there."""
    var stat = lstat(real)
    if not stat:
        return None
    return Optional[Meta](Meta.of(stat.value(), ids))


struct Host(Copyable, Movable):
    """The host: the directory that stands for `/`, and its accounts."""

    var _root: String
    var _ids: Ids

    def __init__(out self, root: String, ids: Ids):
        """The file system under `root`, with the accounts `ids`."""
        self._root = root.copy()
        self._ids = Ids(ids.root, ids.wheel, ids.admin)

    @staticmethod
    def mac() -> Self:
        """A Mac's own file system."""
        return Self("/", Ids.mac())

    def root(self) -> String:
        """The directory that stands for `/`."""
        return self._root.copy()

    def ids(self) -> Ids:
        """The accounts the checks trust."""
        return Ids(self._ids.root, self._ids.wheel, self._ids.admin)

    def real(self, path: String) -> String:
        """Where the logical absolute path `path` is on this host."""
        return join(self._root, _trim_start_slashes(path))

    def meta(self, path: String) raises IoError -> Optional[Meta]:
        """The metadata of `path`, without following a link; `None` when nothing is there."""
        return meta_of(self.real(path), self._ids)

    def through_link(self, path: String) raises IoError -> Bool:
        """Whether a directory above `path` (below `/`) is a link, or is not a directory: a delete through it would reach another
        place than the path names."""
        for parent in parents(path):
            var found = self.meta(parent)
            if found and found.value().kind != Kind.DIR:
                return True
        return False

    def delete_file(self, path: String) raises IoError -> Bool:
        """Deletes the file or link at `path`; a directory, or nothing there, is left."""
        var found = self.meta(path)
        if found and found.value().kind != Kind.DIR:
            unlink(self.real(path))
            return True
        return False

    def delete_empty_dir(self, path: String) raises IoError -> Bool:
        """Deletes the directory at `path` when it is empty; one that is not, or not there, is left."""
        var found = self.meta(path)
        if found and found.value().kind == Kind.DIR:
            if len(list_names(self.real(path))) == 0:
                rmdir(self.real(path))
                return True
        return False


def logical(dir: String, path: String) raises IoError -> String:
    """`path` below `dir` as a logical absolute path, `dir` standing for `/`."""
    var base = _components(dir)
    var all = _components(path)
    var outside = len(all) < len(base)
    if not outside:
        for i in range(len(base)):
            if base[i] != all[i]:
                outside = True
    if outside:
        raise IoError.other("an entry outside the walked directory")
    var out = String()
    for i in range(len(base), len(all)):
        if all[i] == ".." or all[i] == "." or all[i] == "/":
            raise IoError.other("an entry name that is not a plain name")
        out += "/" + all[i]
    return out^


def _components(path: String) -> List[String]:
    """The components of `path` as `Path::components` gives them: `/` for the root, then the names, `.` only at the start
    of a relative path and `..` as they are."""
    var out = List[String]()
    if path.startswith("/"):
        out.append("/")
    for piece in path.split("/"):
        var part = String(piece)
        if part.byte_length() == 0:
            continue
        if part == "." and len(out) > 0:
            continue
        out.append(part^)
    return out^


def _less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b` in byte order."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = min(len(x), len(y))
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def _sorted(var found: List[WalkEntry]) -> List[WalkEntry]:
    """`found` in the byte order of the logical paths (a merge sort, which keeps the order of equal paths, though none
    are)."""
    var n = len(found)
    if n < 2:
        return found^
    var right = List[WalkEntry]()
    var left = List[WalkEntry]()
    for i in range(n):
        if i < n // 2:
            left.append(found[i].copy())
        else:
            right.append(found[i].copy())
    left = _sorted(left^)
    right = _sorted(right^)
    var out = List[WalkEntry]()
    var a = 0
    var b = 0
    while a < len(left) and b < len(right):
        if _less(right[b].path, left[a].path):
            out.append(right[b].copy())
            b += 1
        else:
            out.append(left[a].copy())
            a += 1
    while a < len(left):
        out.append(left[a].copy())
        a += 1
    while b < len(right):
        out.append(right[b].copy())
        b += 1
    return out^


def walk(dir: String, ids: Ids) raises IoError -> List[WalkEntry]:
    """Every entry under `dir`, by its logical path (`/Library/...`, `dir` standing for `/`), with its metadata, links not
    followed, in the byte order of the logical paths. `dir` itself is not listed."""
    var found = List[WalkEntry]()
    var todo = List[String]()
    todo.append(dir.copy())
    while len(todo) > 0:
        var next = todo.pop()
        var entries = list_entries(next)
        for i in range(len(entries)):
            var path = join(next, entries[i].path)
            var meta = Meta.of(entries[i].stat, ids)
            if meta.kind == Kind.DIR:
                todo.append(path.copy())
            found.append(WalkEntry(logical(dir, path), meta^))
    return _sorted(found^)


def file_digest(path: String) raises IoError -> Optional[String]:
    """The SHA-256 of the file at `path`, as 64 lower-case hex digits; `None` when it is no regular file (a link, a directory,
    nothing)."""
    var stat = lstat(path)
    if not stat or stat.value().kind != FileKind.REGULAR:
        return None
    var hasher = Sha256()
    try:
        with open(path, "r") as file:
            while True:
                var chunk = file.read_bytes(_BUFFER)
                if len(chunk) == 0:
                    break
                hasher.update(Span(chunk))
    except e:
        raise IoError.other(String(e))
    var digest = Array[UInt8, 32](fill=0)
    hasher.finalize_into(digest)
    return Optional[String](hex_lower_array_32(digest))


def link_target(path: String) raises IoError -> Optional[String]:
    """The target text of the link at `path`; `None` when it is no link."""
    var stat = lstat(path)
    if stat and stat.value().kind == FileKind.SYMLINK:
        return Optional[String](readlink(path))
    return None


def remove_tree(path: String) raises IoError:
    """Deletes the tree at `path`, making each directory writable first so a sealed (0555) tree goes too; nothing there is
    done already."""
    var stat = lstat(path)
    if not stat:
        return
    if stat.value().kind != FileKind.DIRECTORY:
        unlink(path)
        return
    chmod_path(path, 0o700)
    for name in list_names(path):
        remove_tree(join(path, name))
    rmdir(path)
