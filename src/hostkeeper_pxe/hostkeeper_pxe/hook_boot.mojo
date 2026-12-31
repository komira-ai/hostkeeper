# =============================================================================
# hook_boot.mojo -- the files of the boot directory: the symlink `current` and the version directories. The port of
# crates/hostkeeper-pxe/src/hook/boot.rs.
# =============================================================================
#
# `make_dirs` is `DirBuilder::new().recursive(true).mode(0o755)` (also the lock's), which hostkeeper_steps' `mkdir_p` is not:
# that one asks for the mode 0777, the umask's to narrow.
#
# Deviations from the Rust: a path is text; `remove_tree` is `fs::remove_dir_all` of hostkeeper_pxe's `_sys`, whose error for a
# name that cannot be listed (not UTF-8) is not the Rust's; a link's target that is not UTF-8 cannot be read.
# =============================================================================

from libc.at_calls import MkdirAnswer, at_cwd, mkdirat
from libc.path_calls import FileKind, FileStat

from hostkeeper_steps._sys import IoError, _from_sys, _is_dir, join, lstat, readlink, rename, symlink, unlink

from hostkeeper_pxe._sys import remove_dir_all

comptime CURRENT = "current"
"""The symlink to the version served."""
comptime NEXT = "current-next"
"""The name the new link is made under, then renamed over `current`."""


def make_dirs(path: String) raises IoError:
    """Makes the directory `path` and the ones above it that are missing, at mode 0755 (the umask narrows it): a path that
    exists as a directory is done, and one that exists as anything else is `AlreadyExists`."""
    if _is_dir(path):
        return
    var cut = path.rfind("/").or_else(-1)
    if cut > 0:
        make_dirs(String(path[byte=:cut]))
    var made: MkdirAnswer
    try:
        made = mkdirat(at_cwd(), path, 0o755)
    except e:
        raise _from_sys(e)
    if made == MkdirAnswer.EXISTS and not _is_dir(path):
        raise IoError.os(17)


def point_current(boot_dir: String, version: String) raises IoError:
    """Points `<boot_dir>/current` at `version` (a relative target), atomically: a new link is made under another name and
    renamed over the old."""
    var next = join(boot_dir, NEXT)
    remove_file(next)
    symlink(version, next)
    rename(next, join(boot_dir, CURRENT))


def current_version(boot_dir: String) -> Optional[String]:
    """The version `<boot_dir>/current` points at; none when it is not a link."""
    try:
        return Optional[String](readlink(join(boot_dir, CURRENT)))
    except:
        return None


def is_dir(path: String) -> Bool:
    """Whether `path` is a directory (not a link to one)."""
    try:
        var found = lstat(path)
        return Bool(found) and found.value().kind == FileKind.DIRECTORY
    except:
        return False


def remove_file(path: String) raises IoError:
    """Removes the file or link `path`; one that is not there is not an error. The boot directory is locked, so nothing else
    removes it between the look and the removal."""
    var found: Optional[FileStat]
    try:
        found = lstat(path)
    except:
        return
    if found:
        unlink(path)


def remove_tree(path: String) raises IoError:
    """Removes the directory `path` and all it holds; one that is not there is not an error."""
    var found: Optional[FileStat]
    try:
        found = lstat(path)
    except:
        return
    if found:
        remove_dir_all(path)
