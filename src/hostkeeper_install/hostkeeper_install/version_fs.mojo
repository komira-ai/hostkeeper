# =============================================================================
# version_fs.mojo -- the file-system port of the publish of a version directory (`PackageFs`) and its production
# implementation (`HostFs`).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/version/fs.rs. Every path the port takes is relative to the packages directory
# (`/var/lib/hostkeeper/packages`) and made of plain names: `<service>/.stage-<random>`. `HostFs` opens the packages directory
# once and reaches every path from that handle, one component at a time, never following a link (`openat` with `O_NOFOLLOW`),
# and creates every file and directory afresh (`O_EXCL`, `mkdirat`). So no name can make it write outside the packages
# directory, or through a link inside it, even if a name check before it had a bug. Tests put a fake in front of it to record
# calls and to inject a full disk or a crash at any call.
#
# Deviations from the Rust:
#
#   * `StagedFile` is a trait and a port's `create_file` answers its own type (`PackageFs.File`), where Rust boxes a trait
#     object; a path is a `String`, and the port is not `Copy`: a fake in front of it holds it.
#   * `HostFs.lock` and the names of a directory are the descriptor's: `flock` of the directory's own descriptor, the names
#     through `/proc/self/fd`. A Mac's `/dev/fd/<n>` cannot be listed for a directory (ENOTDIR), so there the names are those of the
#     directory's path under the packages directory. A name that is not UTF-8 is an error of `read_dir`.
#   * `.` as a leading component and `..` are refused as not plain, as `Path::components` names them.
# =============================================================================

from libc.at_calls import OpenFlags
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError

from hostkeeper_install._sys import (
    chmod_fd,
    chown_fd,
    fsync,
    join,
    list_names_of,
    lock_try,
    lstat_in,
    mkdir_in,
    open_in,
    open_path,
    random_hex16,
    rename_in,
    unlink_in,
    write_fd,
)
from hostkeeper_install.version import SERVICE_MODE


struct ServiceLock(Movable):
    """The exclusive publish lock of one service directory (`flock` on the directory), released when it is destroyed. Only
    `HostFs.lock` makes one."""

    var _held: OwnedFd

    def __init__(out self, var held: OwnedFd):
        self._held = held^


@fieldwise_init
struct Owner(Copyable, Equatable, Movable):
    """The owner of everything `HostFs` creates."""

    var uid: UInt32
    var gid: UInt32

    @staticmethod
    def root() -> Self:
        """Root: the owner of every package on a host."""
        return Self(UInt32(0), UInt32(0))

    def __eq__(self, other: Self) -> Bool:
        return self.uid == other.uid and self.gid == other.gid

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait StagedFile(Deinitable, Movable):
    """A file being written by a publish."""

    def write(mut self, bytes: Span[UInt8, _]) raises IoError:
        """Writes all of `bytes`."""
        ...

    def set_mode(mut self, mode: Int) raises IoError:
        """Sets the file's permission bits."""
        ...

    def sync(mut self) raises IoError:
        """Makes the file's contents durable."""
        ...


trait PackageFs(Deinitable, Movable):
    """The calls a publish makes on the disk. Paths are relative to the packages directory."""

    comptime File: StagedFile
    """What `create_file` makes."""

    def read_dir(self, dir: String) raises IoError -> List[String]:
        """The names in the directory `dir` (not `.` and `..`)."""
        ...

    def exists(self, path: String) raises IoError -> Bool:
        """Whether something (of any kind, a link included) is at `path`, looked at without following it. Only a missing entry,
        or a missing parent, is `False`."""
        ...

    def create_service(self, service: String) raises IoError:
        """Makes the service directory `<service>` ready: creates it when it is missing, then, on every call, opens it without
        following a link (a link or a file there is an error), gives it to the owner with mode `SERVICE_MODE` (0711: passed
        through by the service's user to a version an earlier release runs it from, listed by root alone; an earlier release's
        0755 or 0700 is set so here) and makes its entry in the packages directory durable. So a call stopped half-way, by a
        crash or a failed fsync, is finished by the next one."""
        ...

    def lock(self, service: String) raises IoError -> ServiceLock:
        """Takes the exclusive publish lock of the service directory `<service>`, without waiting: `EAGAIN` while another
        holder has it. Held until the lock is destroyed."""
        ...

    def create_stage(self, service: String) raises IoError -> String:
        """Creates a new, empty directory `<service>/.stage-<random>` with mode 0700 in the existing service directory, and
        returns its path."""
        ...

    def create_file(self, path: String) raises IoError -> Self.File:
        """Creates the new, empty file `path`, mode 0600, open for writing."""
        ...

    def set_mode(self, path: String, mode: Int) raises IoError:
        """Sets the permission bits of `path` (a directory, in a publish)."""
        ...

    def sync_dir(self, path: String) raises IoError:
        """Makes the entries of the directory `path` durable."""
        ...

    def rename(self, from_path: String, to_path: String) raises IoError:
        """Renames `from_path` to `to_path`, replacing a file at `to_path`."""
        ...

    def remove_tree(self, path: String) raises IoError:
        """Removes `path` and everything below it, never following a link. Nothing there is not an error."""
        ...

    def real_path(self, path: String) -> String:
        """Where `path` is, for the readers that take a path: the fill of a staging directory and the digest of the staged
        tree."""
        ...


def _dir_flags() -> OpenFlags:
    return OpenFlags.READ_ONLY | OpenFlags.DIRECTORY | OpenFlags.NO_FOLLOW


def _not_plain() -> IoError:
    return IoError.own(IoError.INVALID_INPUT, "a package path is relative and made of plain names")


def _plain_names(path: String) raises IoError -> List[String]:
    """The names of the relative `path`, which must be made of plain names alone (`Path::components`: no root, no `..`, no
    leading `.`)."""
    var names = List[String]()
    if path.startswith("/"):
        raise _not_plain()
    for piece in path.split("/"):
        var part = String(piece)
        if part.byte_length() == 0:
            continue
        if part == "..":
            raise _not_plain()
        if part == "." and len(names) == 0:
            raise _not_plain()
        if part != ".":
            names.append(part^)
    if len(names) == 0:
        raise _not_plain()
    return names^


struct _Parent(Movable):
    """The directory that holds the last component of a path, and that component."""

    var at: OwnedFd
    var name: String

    def __init__(out self, var at: OwnedFd, name: String):
        self.at = at^
        self.name = name.copy()


struct HostFile(StagedFile, Movable):
    """A file `HostFs` created."""

    var _fd: OwnedFd
    var _path: String

    def __init__(out self, var fd: OwnedFd, path: String):
        self._fd = fd^
        self._path = path.copy()

    def write(mut self, bytes: Span[UInt8, _]) raises IoError:
        write_fd(self._fd, bytes, self._path)

    def set_mode(mut self, mode: Int) raises IoError:
        chmod_fd(self._fd, mode)

    def sync(mut self) raises IoError:
        fsync(self._fd)


struct HostFs(PackageFs, Movable):
    """The packages directory of the host."""

    comptime File = HostFile
    var _root: String
    var _fd: OwnedFd
    var _owner: Owner

    def __init__(out self, var root: String, var fd: OwnedFd, owner: Owner):
        self._root = root^
        self._fd = fd^
        self._owner = Owner(owner.uid, owner.gid)

    @staticmethod
    def open(root: String, owner: Owner) raises IoError -> HostFs:
        """Opens the packages directory `root`, which must be a directory (not a link). Everything created through it is given
        to `owner`: `Owner.root()` in the daemon."""
        var fd = open_path(root, _dir_flags())
        return HostFs(root.copy(), fd^, owner)

    def _parent(self, path: String) raises IoError -> _Parent:
        """The directory that holds the last component of `path`, reached without following a link, and that component."""
        var names = _plain_names(path)
        var at = open_in(self._fd, ".", _dir_flags())
        for i in range(len(names) - 1):
            at = open_in(at, names[i], _dir_flags())
        return _Parent(at^, names[len(names) - 1])

    def _open_at(self, path: String, dir: Bool) raises IoError -> OwnedFd:
        """Opens `path` without following it: a directory with `O_DIRECTORY` when `dir`."""
        var parent = self._parent(path)
        if dir:
            return open_in(parent.at, parent.name, _dir_flags())
        return open_in(parent.at, parent.name, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW)

    def _give(self, fd: OwnedFd) raises IoError:
        chown_fd(fd, self._owner.uid, self._owner.gid)

    def _make_dir(self, at: OwnedFd, name: String, mode: Int) raises IoError:
        """`mkdirat`, then the new directory given to the owner with `mode` (not narrowed by the umask)."""
        if not mkdir_in(at, name, 0o700):
            raise IoError.os(17)
        var fd = open_in(at, name, _dir_flags())
        self._give(fd)
        chmod_fd(fd, mode)

    def read_dir(self, dir: String) raises IoError -> List[String]:
        var fd = self._open_at(dir, True)
        return list_names_of(fd, self.real_path(dir))

    def exists(self, path: String) raises IoError -> Bool:
        var parent: _Parent
        try:
            parent = self._parent(path)
        except e:
            if e.kind == IoError.NOT_FOUND:
                return False
            raise e^
        return Bool(lstat_in(parent.at, parent.name))

    def create_service(self, service: String) raises IoError:
        var parent = self._parent(service)
        _ = mkdir_in(parent.at, parent.name, 0o700)
        var fd = open_in(parent.at, parent.name, _dir_flags())
        self._give(fd)
        chmod_fd(fd, SERVICE_MODE)
        fsync(parent.at)

    def lock(self, service: String) raises IoError -> ServiceLock:
        var fd = self._open_at(service, True)
        if not lock_try(fd):
            raise IoError.os(11)
        return ServiceLock(fd^)

    def create_stage(self, service: String) raises IoError -> String:
        var stage = join(service, ".stage-" + random_hex16())
        var parent = self._parent(stage)
        self._make_dir(parent.at, parent.name, 0o700)
        return stage^

    def create_file(self, path: String) raises IoError -> HostFile:
        var parent = self._parent(path)
        var fd = open_in(
            parent.at,
            parent.name,
            OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE | OpenFlags.NO_FOLLOW,
            0o600,
        )
        self._give(fd)
        return HostFile(fd^, path)

    def set_mode(self, path: String, mode: Int) raises IoError:
        var fd = self._open_at(path, False)
        chmod_fd(fd, mode)

    def sync_dir(self, path: String) raises IoError:
        var fd = self._open_at(path, True)
        fsync(fd)

    def rename(self, from_path: String, to_path: String) raises IoError:
        var from_parent = self._parent(from_path)
        var to_parent = self._parent(to_path)
        rename_in(from_parent.at, from_parent.name, to_parent.at, to_parent.name)

    def remove_tree(self, path: String) raises IoError:
        var parent = self._parent(path)
        _remove_at(parent.at, parent.name, self.real_path(path))

    def real_path(self, path: String) -> String:
        return join(self._root, path)


def _remove_at(at: OwnedFd, name: String, path: String) raises IoError:
    """Removes `name` in the directory `at` (whose path is `path`, that of `name` below it) and everything below it, never following a
    link. A directory is opened to its owner first, so a read-only tree can be emptied."""
    var found = lstat_in(at, name)
    if not found:
        return
    if found.value().kind != FileKind.DIRECTORY:
        unlink_in(at, name, False)
        return
    var fd = open_in(at, name, _dir_flags())
    chmod_fd(fd, 0o700)
    for child in list_names_of(fd, path):
        _remove_at(fd, child, join(path, child))
    unlink_in(at, name, True)
