# =============================================================================
# collect_root.mojo -- the directory a collector reads the host's absolute paths under.
# =============================================================================
#
# Ports `HostRoot` of crates/hostkeeper-daemon/src/maintenance_collect.rs (lines 108 to 176): the directory a collector reads the
# host's absolute paths under, `/` on a host.
#
# Deviations from the Rust:
#   * `is_file` and `is_dir` follow links as `Path::is_file` and `Path::is_dir` do, built from `lstat` and `real_path` (a dangling
#     link is neither).
#   * `dirs_in` is byte-sorted (the Rust's is `read_dir` order, "in no order"); an entry that cannot be read is left out as in the
#     Rust.
#   * Error texts are `<path> could not be read: <io error>` with the host's path; the io error is `IoError`'s text.
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, join, list_names, lstat, read_text, real_path


struct HostRoot(Copyable, Equatable, Movable):
    """The directory a collector reads the host's absolute paths under: `/` on a host."""

    var _dir: String

    def __init__(out self, dir: String):
        self._dir = dir.copy()

    @staticmethod
    def host() -> Self:
        """The host's own files."""
        return Self("/")

    @staticmethod
    def at(dir: String) -> Self:
        """The files under `dir`, for a test's fixture."""
        return Self(dir)

    def path(self, path: String) -> String:
        """Where the host's absolute `path` is under this root (every leading `/` of `path` is dropped)."""
        var bytes = path.as_bytes()
        var at = 0
        while at < len(bytes) and bytes[at] == UInt8(ord("/")):
            at += 1
        return join(self._dir, String(path[byte=at:]))

    def read(self, path: String) raises String -> String:
        """The text of the host's file `path`; why it could not be read, naming the host's path."""
        try:
            return read_text(self.path(path))
        except e:
            raise path + " could not be read: " + e.message

    def read_if_there(self, path: String) raises String -> Optional[String]:
        """The text of the host's file `path`, or `None` when there is none; why a file that is there could not be read."""
        try:
            return Optional[String](read_text(self.path(path)))
        except e:
            if e.kind == IoError.NOT_FOUND:
                return None
            raise path + " could not be read: " + e.message

    def exists(self, path: String) -> Bool:
        """Whether the host's `path` is there, as a file or anything else (a last link that dangles is there too)."""
        try:
            return Bool(lstat(self.path(path)))
        except:
            return False

    def _follow_kind(self, path: String) -> Optional[FileKind]:
        """What the host's `path` is with its links followed; none when there is nothing or a link dangles."""
        try:
            var found = lstat(self.path(path))
            if not found:
                return None
            if found.value().kind != FileKind.SYMLINK:
                return Optional[FileKind](found.value().kind)
            var target = lstat(real_path(self.path(path)))
            if not target:
                return None
            return Optional[FileKind](target.value().kind)
        except:
            return None

    def is_file(self, path: String) -> Bool:
        """Whether the host's `path` is a regular file, links followed."""
        var kind = self._follow_kind(path)
        return Bool(kind) and kind.value() == FileKind.REGULAR

    def is_dir(self, path: String) -> Bool:
        """Whether the host's `path` is a directory, links followed."""
        var kind = self._follow_kind(path)
        return Bool(kind) and kind.value() == FileKind.DIRECTORY

    def dirs_in(self, path: String) raises String -> List[String]:
        """The names of the directories in the host's directory `path`, byte-sorted; an entry that cannot be read is left out."""
        var names: List[String]
        try:
            names = list_names(self.path(path))
        except e:
            raise path + " could not be read: " + e.message
        var out = List[String]()
        for i in range(len(names)):
            if self.is_dir(join(path, names[i])):
                out.append(names[i].copy())
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self._dir == other._dir

    def __ne__(self, other: Self) -> Bool:
        return self._dir != other._dir
