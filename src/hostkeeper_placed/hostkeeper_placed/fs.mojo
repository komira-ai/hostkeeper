# =============================================================================
# fs.mojo -- the filesystem port: every read and write of this crate goes through an `Fs`, with paths spelt as the host
# names them.
# =============================================================================
#
# The port of crates/hostkeeper-placed/src/fs.rs. `RealFs` reads and writes them under a root directory (`/` on a host, a
# scratch directory in a test); `fakes.FaultFs` wraps it to record each write and to fail the n-th one, which is how a crash
# between any two writes is simulated. A path is a `String`; an error is an `IoError`; the names of a directory are `String`s
# (a name that is not UTF-8 cannot be listed). An `Fs` is a handle: its copies are the one filesystem (`RealFs` holds only its
# root, which a copy repeats).
# =============================================================================

from libc.path_calls import FileKind as _StatKind

from hostkeeper_placed._sys import (
    IoError,
    chmod,
    fsync_path,
    join,
    list_names,
    lstat,
    mkdir_p,
    read_file,
    readlink,
    rename,
    rmdir,
    symlink,
    unlink,
    write_nofollow,
)


struct FileKind(Equatable, ImplicitlyCopyable, Movable, Writable):
    """What is at a path, the path itself and not what a link at it points at."""

    comptime FILE = FileKind(0)
    """A regular file."""
    comptime DIR = FileKind(1)
    """A directory."""
    comptime SYMLINK = FileKind(2)
    """A link."""
    comptime OTHER = FileKind(3)
    """A socket, a pipe or a device."""
    var _value: Int

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        if self._value == 0:
            writer.write("File")
        elif self._value == 1:
            writer.write("Dir")
        elif self._value == 2:
            writer.write("Symlink")
        else:
            writer.write("Other")


trait Fs(Copyable, Deinitable, Movable):
    """The filesystem operations of this crate and of its caller's removal of a service's directories. Reads: `read`, `kind`,
    `read_link`, `list`. Every other method writes."""

    def host_path(self, path: String) -> String:
        """Where `path` is on the disk this process sees: the path a reader that opens files itself is given."""
        ...

    def read(self, path: String) raises IoError -> List[UInt8]:
        """The bytes of the file `path`."""
        ...

    def kind(self, path: String) raises IoError -> Optional[FileKind]:
        """What is at `path`, not following a link; `None` when nothing is."""
        ...

    def read_link(self, path: String) raises IoError -> String:
        """The target of the link at `path`, as it was written."""
        ...

    def list(self, dir: String) raises IoError -> List[String]:
        """The names in the directory `dir`, sorted."""
        ...

    def write(self, path: String, bytes: List[UInt8]) raises IoError:
        """Creates or truncates the file `path`, not through a link, and writes `bytes` to it."""
        ...

    def sync_file(self, path: String) raises IoError:
        """`fsync` of the file `path`."""
        ...

    def sync_dir(self, dir: String) raises IoError:
        """`fsync` of the directory `dir`."""
        ...

    def rename(self, src: String, dst: String) raises IoError:
        """Moves `src` to `dst`, replacing it."""
        ...

    def symlink(self, target: String, link: String) raises IoError:
        """Makes a link at `link` whose target is `target`, written as it is."""
        ...

    def remove_file(self, path: String) raises IoError:
        """Removes the file or link `path`."""
        ...

    def remove_dir(self, dir: String) raises IoError:
        """Removes the empty directory `dir`."""
        ...

    def create_dirs(self, dir: String) raises IoError:
        """Makes `dir` and its missing parents, each mode 0755 whatever the creation mask."""
        ...


struct RealFs(Fs, Copyable, Movable):
    """The filesystem, every path read under `root`."""

    var _root: String

    def __init__(out self, root: String):
        """Reads and writes every path under `root`: `/` on a host."""
        self._root = root.copy()

    def host_path(self, path: String) -> String:
        """`path` under the root, with only its plain components: `/`, `.` and `..` are dropped, so no spelling of a path
        reaches above the root. Links on the way are the host's own and are followed as the host follows them."""
        var plain = String()
        for piece in path.split("/"):
            var part = String(piece)
            if part == "" or part == "." or part == "..":
                continue
            if plain.byte_length() > 0:
                plain += "/"
            plain += part
        if plain.byte_length() == 0:
            return self._root.copy()
        return join(self._root, plain)

    def read(self, path: String) raises IoError -> List[UInt8]:
        return read_file(self.host_path(path))

    def kind(self, path: String) raises IoError -> Optional[FileKind]:
        var found = lstat(self.host_path(path))
        if not found:
            return None
        var kind = found.value().kind
        if kind == _StatKind.SYMLINK:
            return Optional[FileKind](FileKind.SYMLINK)
        if kind == _StatKind.DIRECTORY:
            return Optional[FileKind](FileKind.DIR)
        if kind == _StatKind.REGULAR:
            return Optional[FileKind](FileKind.FILE)
        return Optional[FileKind](FileKind.OTHER)

    def read_link(self, path: String) raises IoError -> String:
        return readlink(self.host_path(path))

    def list(self, dir: String) raises IoError -> List[String]:
        return list_names(self.host_path(dir))

    def write(self, path: String, bytes: List[UInt8]) raises IoError:
        write_nofollow(self.host_path(path), Span(bytes))

    def sync_file(self, path: String) raises IoError:
        fsync_path(self.host_path(path))

    def sync_dir(self, dir: String) raises IoError:
        fsync_path(self.host_path(dir))

    def rename(self, src: String, dst: String) raises IoError:
        rename(self.host_path(src), self.host_path(dst))

    def symlink(self, target: String, link: String) raises IoError:
        symlink(target, self.host_path(link))

    def remove_file(self, path: String) raises IoError:
        unlink(self.host_path(path))

    def remove_dir(self, dir: String) raises IoError:
        rmdir(self.host_path(dir))

    def create_dirs(self, dir: String) raises IoError:
        """Each directory made gets mode 0755 whatever the creation mask; directories that were there are left as they are."""
        var host = self.host_path(dir)
        var missing = List[String]()
        var at = host.copy()
        while True:
            var there = True
            try:
                there = Bool(lstat(at))
            except:
                there = False
            if there:
                break
            missing.append(at.copy())
            var cut = at.rfind("/").or_else(-1)
            if cut <= 0:
                break
            var parent = String(at[byte=:cut])
            at = parent^
        mkdir_p(host)
        for made in missing:
            chmod(made, 0o755)
