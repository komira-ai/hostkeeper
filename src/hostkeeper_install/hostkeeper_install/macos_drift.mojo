# =============================================================================
# macos_drift.mojo -- drift (packages-repositories.md section 4.7): at every heartbeat the observer reads the receipt,
# `/var/db/receipts/<identifier>.plist`, with no tool run, and the files of the recorded version's tree. It compares each
# installed file's size, mode and modification time with what it saw last, and hashes against `tree/` only a file whose values
# changed (and every file once after the daemon starts). A receipt at another version than the record's, a receipt where no
# record names the package, a record with no receipt, or a payload file missing or with other bytes is drift; the next
# `install` or `update` corrects it (`drift_repaired`).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/drift.rs.
#
# Deviations from the Rust: `Seen` keeps its files as parallel lists (path, size, mode, modification time in nanoseconds, and
# whether it was the sealed copy), kept sorted by path; a file's modification time is one number of nanoseconds, where the
# Rust keeps seconds and nanoseconds; `hashed` is a field.
# =============================================================================

from hostkeeper_steps._sys import IoError

from hostkeeper_install._sys import join, lstat, read_file
from hostkeeper_install.host import Host, Kind, walk
from hostkeeper_install.macos_activate import same
from hostkeeper_install.macos_order import TREE
from hostkeeper_install.macos_receipt import Receipt, parse_receipt_file, receipt_file
from hostkeeper_install.macos_record import PkgRecord
from hostkeeper_install.macos_tree import Tree


struct Drift(Copyable, Equatable, Movable):
    """What the observer found: the receipt's version and the record's, and the payload files that are missing or differ."""

    var found: Optional[String]
    var recorded: Optional[String]
    var files: List[String]

    def __init__(out self, var found: Optional[String], var recorded: Optional[String], var files: List[String]):
        self.found = found^
        self.recorded = recorded^
        self.files = files^

    def __eq__(self, other: Self) -> Bool:
        return _same(self.found, other.found) and _same(self.recorded, other.recorded) and self.files == other.files

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _same(a: Optional[String], b: Optional[String]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return not a or a.value() == b.value()


struct _Stat(Copyable, Equatable, Movable):
    """An installed file's size, mode and modification time."""

    var size: Int
    var mode: Int
    var mtime_ns: Int

    def __init__(out self, size: Int, mode: Int, mtime_ns: Int):
        self.size = size
        self.mode = mode
        self.mtime_ns = mtime_ns

    def __eq__(self, other: Self) -> Bool:
        return self.size == other.size and self.mode == other.mode and self.mtime_ns == other.mtime_ns

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Seen(Copyable, Movable):
    """What the observer saw of each installed file, and whether it was its sealed copy then. One per service, kept between
    heartbeats; a new one after the daemon starts hashes every file."""

    var _paths: List[String]
    var _stats: List[_Stat]
    var _ok: List[Bool]
    var hashed: List[String]
    """The files hashed by the last `observe`, so a test can tell a hash from a reuse."""

    def __init__(out self):
        self._paths = List[String]()
        self._stats = List[_Stat]()
        self._ok = List[Bool]()
        self.hashed = List[String]()

    def _find(self, path: String) -> Int:
        for i in range(len(self._paths)):
            if self._paths[i] == path:
                return i
        return -1

    def _forget(mut self, path: String):
        var at = self._find(path)
        if at >= 0:
            _ = self._paths.pop(at)
            _ = self._stats.pop(at)
            _ = self._ok.pop(at)

    def _remember(mut self, path: String, stat: _Stat, ok: Bool):
        var at = self._find(path)
        if at >= 0:
            self._stats[at] = stat.copy()
            self._ok[at] = ok
            return
        self._paths.append(path.copy())
        self._stats.append(stat.copy())
        self._ok.append(ok)

    def _keep_only(mut self, tree: Tree):
        var paths = List[String]()
        var stats = List[_Stat]()
        var oks = List[Bool]()
        for i in range(len(self._paths)):
            if tree.has(self._paths[i]):
                paths.append(self._paths[i].copy())
                stats.append(self._stats[i].copy())
                oks.append(self._ok[i])
        self._paths = paths^
        self._stats = stats^
        self._ok = oks^


def observe(
    host: Host,
    identifier: String,
    record: Optional[PkgRecord],
    dir: Optional[String],
    mut seen: Seen,
) raises IoError -> Optional[Drift]:
    """The drift of the package `identifier` on `host`: `record` is its record, `dir` the recorded version's directory (when
    it is on the host). `None`: none."""
    seen.hashed = List[String]()
    var found = Optional[String]()
    var receipt = _read_receipt(host, identifier)
    if receipt:
        found = Optional[String](receipt.value().version.copy())
    var recorded = Optional[String]()
    if record and not record.value().pending:
        recorded = Optional[String](record.value().version.copy())
    var files = List[String]()
    if dir and recorded:
        var tree_dir = join(dir.value(), TREE)
        var tree = Tree.from_walk(walk(tree_dir, host.ids()))
        for entry in tree.entries:
            if entry.meta.kind == Kind.DIR:
                continue
            if not _intact(host, seen, tree_dir, entry.path, entry.meta.kind):
                files.append(entry.path.copy())
        seen._keep_only(tree)
    var pending = Bool(record) and record.value().pending
    if pending or (_same(found, recorded) and len(files) == 0):
        return None
    return Optional[Drift](Drift(found^, recorded^, files^))


def _intact(host: Host, mut seen: Seen, tree_dir: String, path: String, kind: Kind) raises IoError -> Bool:
    """Whether the installed `path` is its sealed copy, hashing it only when its size, mode or time changed since it was last
    seen."""
    var real = host.real(path)
    var found = lstat(real)
    if not found:
        seen._forget(path)
        return False
    var stat = _Stat(found.value().size, found.value().mode, found.value().mtime_ns)
    var at = seen._find(path)
    if at >= 0 and seen._stats[at] == stat:
        return seen._ok[at]
    var ok = same(join(tree_dir, String(path[byte=1:])), real, kind)
    seen.hashed.append(path.copy())
    seen._remember(path, stat, ok)
    return ok


def _read_receipt(host: Host, identifier: String) raises IoError -> Optional[Receipt]:
    """The receipt file of `identifier`, `None` when there is none."""
    var bytes: List[UInt8]
    try:
        bytes = read_file(host.real(receipt_file(identifier)))
    except e:
        if e.kind == IoError.NOT_FOUND:
            return None
        raise e^
    try:
        return Optional[Receipt](parse_receipt_file(Span(bytes)))
    except e:
        raise IoError.other("the receipt of " + identifier + " " + String(e))
