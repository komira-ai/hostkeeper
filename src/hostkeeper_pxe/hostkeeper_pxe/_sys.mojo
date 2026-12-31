# =============================================================================
# _sys.mojo -- the package's file layer where hostkeeper_steps' `_sys` has no call: a read at an offset, a file made new
# at a mode, and a directory tree removed strictly.
# =============================================================================
#
# Everything else (`join`, `read_file`, `mkdir`, `chmod`, `list_entries`, `open_nofollow`, `read_some`, `fstat_fd`, ...)
# is hostkeeper_steps' `_sys`, whose `IoError` this package raises too. This module adds:
#
#   * `pread` -- the Rust `FileExt::read_exact_at`: exactly `len` bytes at `start` of an open file, `UNEXPECTED_EOF` when
#     the file ends first (the one `ErrorKind` this package needs that `IoError` has no constant for);
#   * `create_new` -- `OpenOptions::new().write(true).create_new(true).mode(mode)`: a new file, exclusively, never through
#     a link, then its mode set exactly (the umask does not narrow it);
#   * `write_bytes` -- `fs::write`: a file made or emptied and written;
#   * `remove_dir_all` -- `fs::remove_dir_all`: a directory and everything below it, a link not followed, and a path that
#     is not there is `NotFound` (hostkeeper_steps' `remove_tree` forgives that, and every failure to look).
#
# FFI-BOUNDARY: this module (below, and at each call).
#
# This module is the one owner of the `pread` external call of this package: pread(2) takes the descriptor, a buffer
# and its length, and an offset; the buffer is a `List` of exactly the length asked, alive across the synchronous call,
# and the call keeps no pointer. Everything else is komira's `libc` through hostkeeper_steps' `_sys`.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, unlinkat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind
from libc.sys_error import SysError
from std.ffi import external_call, get_errno

from hostkeeper_steps._sys import (
    IoError,
    _fchmod,
    _from_sys,
    _open,
    _write_all,
    join,
    list_entries,
    lstat,
    unlink,
)

comptime UNEXPECTED_EOF: Int = 9
"""`ErrorKind::UnexpectedEof`: `IoError.kind` of a read that found the file shorter than asked."""

comptime PREAD_CHUNK: Int = 1 << 24
"""The most a single `pread` of this module asks for (an answer never needs more than a chunk at a time)."""


def pread(fd: OwnedFd, start: UInt64, len: Int) raises IoError -> List[UInt8]:
    """Exactly `len` bytes of the open file `fd` from offset `start`: `read_exact_at`. A file shorter than `start + len` is an
    `UNEXPECTED_EOF` error ("failed to fill whole buffer"), never a short answer."""
    return pread_fd(fd.raw(), start, len)


def pread_fd(fd: Int32, start: UInt64, len: Int) raises IoError -> List[UInt8]:
    """`pread` of the descriptor number `fd`, which the caller keeps open for the call."""
    var out = List[UInt8](length=len, fill=UInt8(0))
    var done = 0
    while done < len:
        # FFI-BOUNDARY: pread(2) takes the descriptor, a buffer address and its length, and an offset.
        # SAFETY: `out` holds `len` bytes, of which `len - done` from `done` are asked for; it is alive across this
        # synchronous call, which keeps no pointer to it.
        var n = Int(
            external_call["pread", Int](
                fd,
                out.unsafe_ptr() + done,
                UInt64(len - done),
                Int64(start + UInt64(done)),
            )
        )
        if n < 0:
            raise IoError.os(Int(get_errno().value))
        if n == 0:
            raise IoError.own(UNEXPECTED_EOF, "failed to fill whole buffer")
        done += n
    return out^


def create_new(path: String, mode: Int) raises IoError -> OwnedFd:
    """Makes the file `path` and opens it for writing: exclusively (a name that exists in any form is `AlreadyExists`),
    never through a link, with its mode set to exactly `mode` whatever the umask."""
    var fd = _open(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE | OpenFlags.NO_FOLLOW, mode)
    _fchmod(fd, mode)
    return fd^


def write_bytes(path: String, data: Span[UInt8, _]) raises IoError:
    """Writes `data` as the whole content of `path`, which is made or emptied: `fs::write`."""
    var fd = _open(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE)
    _write_all(fd, data, path)


def _rmdir(path: String) raises IoError:
    try:
        unlinkat(at_cwd(), path, True)
    except e:
        raise _from_sys(e)


def remove_dir_all(path: String) raises IoError:
    """Removes the directory `path` and everything below it, a link below it not followed (only the link goes): `fs::remove_dir_all`. A
    path with nothing at it is `NotFound`, and the first thing that cannot be removed ends the removal with its error."""
    var found = lstat(path)
    if not found:
        raise IoError.os(2)
    if found.value().kind != FileKind.DIRECTORY:
        unlink(path)
        return
    var entries = list_entries(path)
    for i in range(len(entries)):
        var child = join(path, entries[i].path)
        if entries[i].stat.kind == FileKind.DIRECTORY:
            remove_dir_all(child)
        else:
            unlink(child)
    _rmdir(path)
