# =============================================================================
# macos_tree.mojo -- a tree of entries by logical path: what `Bom` listing and a walk of a payload give, as the Rust
# `BTreeMap<String, Meta>`, and the `Debug` text of a `Meta`.
# =============================================================================
#
# Not in the Rust, which has `BTreeMap`: a `Tree` is a list of entries kept in the byte order of their paths, so that a walk,
# a listing and a comparison of two trees read the same as the Rust map does. `from_walk` takes what `host.walk` answers.
# =============================================================================

from hostkeeper_install.host import Kind, Meta, WalkEntry


def less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b` in byte order."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = min(len(x), len(y))
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def kind_debug(kind: Kind) -> String:
    """The Rust `Debug` text of a `Kind`."""
    if kind == Kind.FILE:
        return "File"
    if kind == Kind.DIR:
        return "Dir"
    if kind == Kind.LINK:
        return "Link"
    return "Other"


def meta_debug(meta: Meta) -> String:
    """The Rust `Debug` text of a `Meta`: `Meta { kind: File, mode: 493, uid: 0, gid: 0 }`."""
    return (
        "Meta { kind: "
        + kind_debug(meta.kind)
        + ", mode: "
        + String(meta.mode)
        + ", uid: "
        + String(meta.uid)
        + ", gid: "
        + String(meta.gid)
        + " }"
    )


struct Tree(Copyable, Movable, Sized):
    """The entries of a tree by logical path, in byte order of the paths."""

    var entries: List[WalkEntry]

    def __init__(out self):
        self.entries = List[WalkEntry]()

    @staticmethod
    def from_walk(var walked: List[WalkEntry]) -> Self:
        """The tree a `host.walk` answered (already in byte order)."""
        var out = Self()
        out.entries = walked^
        return out^

    def __len__(self) -> Int:
        return len(self.entries)

    def _place(self, path: String) -> Int:
        """The index of the first entry whose path is not before `path`."""
        var low = 0
        var high = len(self.entries)
        while low < high:
            var mid = (low + high) // 2
            if less(self.entries[mid].path, path):
                low = mid + 1
            else:
                high = mid
        return low

    def has(self, path: String) -> Bool:
        var at = self._place(path)
        return at < len(self.entries) and self.entries[at].path == path

    def get(self, path: String) -> Optional[Meta]:
        """The entry at `path`."""
        var at = self._place(path)
        if at < len(self.entries) and self.entries[at].path == path:
            return Optional[Meta](self.entries[at].meta)
        return None

    def insert(mut self, path: String, meta: Meta):
        """Sets the entry at `path`, replacing one there."""
        var at = self._place(path)
        if at < len(self.entries) and self.entries[at].path == path:
            self.entries[at].meta = meta
            return
        self.entries.insert(at, WalkEntry(path.copy(), meta))

    def remove(mut self, path: String):
        """Drops the entry at `path`."""
        var at = self._place(path)
        if at < len(self.entries) and self.entries[at].path == path:
            _ = self.entries.pop(at)

    def paths(self) -> List[String]:
        """The paths, in byte order."""
        var out = List[String]()
        for entry in self.entries:
            out.append(entry.path.copy())
        return out^

    def files(self) -> List[String]:
        """The paths of the files and links (no directory), in byte order."""
        var out = List[String]()
        for entry in self.entries:
            if entry.meta.kind != Kind.DIR:
                out.append(entry.path.copy())
        return out^
