# =============================================================================
# proc.mojo -- the real process probe over `/proc` (Linux).
# =============================================================================
#
# The port of crates/hostkeeper-observe/src/proc.rs.
# - Identity: field 22 of `<root>/<pid>/stat`, the start time in clock ticks since boot, read after the last `)` so a command
#   name holding spaces or parentheses cannot shift the fields.
# - The executable: `<root>/<pid>/exe` is opened (or described) through the link, which reaches the inode the process runs
#   even when the file at its path was replaced or removed; the digest is read from that open descriptor
#   (`digest_open_file`) and never from the path.
# The root is `/proc` in the daemon; the tests give a directory of their own.
#
# Deviations from the Rust:
# - The stat of the executable is of a descriptor opened through the link with `O_PATH` (`fstat`), as komira's `libc` has no
#   stat that follows a link. `O_PATH` asks for no right to read the file, so the facts, and the files that can be described
#   (an executable the caller may run but not read), are those the Rust `fs::metadata` gives.
# - `digest_open_file` reads the descriptor from where its offset is (a descriptor just opened is at its start), where the
#   Rust reads by offset from 0: komira's `libc` has no positioned read.
# - The SHA-256 is komira's `crypto.Sha256` (an audited library; no digest is computed in Mojo).
# - A field of the stat line is separated by ASCII white space.
# - The error of an I/O failure on a path reads `<path>: <error>`, the error as `IoError` writes it.
# =============================================================================

from crypto import Sha256
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.owned_fd import OwnedFd

from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.limits import Digest
from hostkeeper_observe.ports import ExeStat, ProcessIdentity, ProcessProbe
from hostkeeper_steps._sys import IoError, fstat_fd, join, read_some, read_text

comptime CHUNK: Int = 64 * 1024
"""How many bytes one read of the executable takes."""


struct ProcProbe(Copyable, Movable, ProcessProbe):
    """The process probe over a `/proc` tree."""

    var root: String
    """The directory of the tree."""

    def __init__(out self, root: String):
        self.root = root.copy()

    def _entry(self, pid: UInt32, name: String) -> String:
        """The path of `name` in the directory of `pid`."""
        return join(join(self.root, String(Int(pid))), name)

    def identity(self, pid: UInt32) raises ObserveError -> ProcessIdentity:
        var path = self._entry(pid, "stat")
        var text = String()
        try:
            text = read_text(path)
        except e:
            raise _because(pid, path, String(e))
        var start = _start_time(text)
        if not start:
            raise _because(pid, path, "no start time in field 22")
        return ProcessIdentity(pid, start.value())

    def exe_stat(self, pid: UInt32) raises ObserveError -> ExeStat:
        var path = self._entry(pid, "exe")
        try:
            var fd = _open_path(path)
            var meta = fstat_fd(fd)
            return ExeStat(UInt64(meta.size), Int64(meta.mtime_ns // 1_000_000_000), Int64(meta.mtime_ns % 1_000_000_000))
        except e:
            raise _because(pid, path, String(e))

    def exe_digest(self, pid: UInt32) raises ObserveError -> Digest:
        var path = self._entry(pid, "exe")
        try:
            var fd = _open_following(path)
            return digest_open_file(fd)
        except e:
            raise _because(pid, path, String(e))


def _because(pid: UInt32, path: String, why: String) -> ObserveError:
    """The error of `pid` for a failure on `path`."""
    return ObserveError.process(pid, path + ": " + why)


def _open_path(path: String) raises IoError -> OwnedFd:
    """Opens `path` with `O_PATH`, following a link at its end: a descriptor that only names the file, so that it can be
    described with no right to read it, as a stat of the path can."""
    try:
        return openat(at_cwd(), path, OpenFlags.PATH)
    except e:
        raise IoError.os(Int(e.code))


def _open_following(path: String) raises IoError -> OwnedFd:
    """Opens `path` for reading, following a link at its end."""
    try:
        return openat(at_cwd(), path, OpenFlags.READ_ONLY)
    except e:
        raise IoError.os(Int(e.code))


def _parse_u64(text: String) -> Optional[UInt64]:
    """The number `text` writes as Rust's `u64::from_str` reads it: digits, with one `+` before them allowed."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at >= len(bytes):
        return Optional[UInt64]()
    var value = UInt64(0)
    for i in range(at, len(bytes)):
        var b = Int(bytes[i])
        if b < ord("0") or b > ord("9"):
            return Optional[UInt64]()
        var digit = UInt64(b - ord("0"))
        if value > (UInt64.MAX - digit) // UInt64(10):
            return Optional[UInt64]()
        value = value * UInt64(10) + digit
    return Optional[UInt64](value)


def _start_time(stat: String) -> Optional[UInt64]:
    """Field 22 of a `/proc/<pid>/stat` line: the 20th field after the command name's closing `)`."""
    var bytes = stat.as_bytes()
    var close = -1
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord(")")):
            close = i
    if close < 0:
        return Optional[UInt64]()
    var after = String(stat[byte = close + 1 :])
    var field = 0
    var cur = String()
    for b in after.as_bytes():
        var space = b == UInt8(32) or (b >= UInt8(9) and b <= UInt8(13))
        if space:
            if cur.byte_length() > 0:
                if field == 19:
                    return _parse_u64(cur)
                field += 1
                cur = String()
        else:
            cur += chr(Int(b))
    if cur.byte_length() > 0 and field == 19:
        return _parse_u64(cur)
    return Optional[UInt64]()


def digest_open_file(fd: OwnedFd) raises IoError -> Digest:
    """The SHA-256 of the whole of an open file, read through the descriptor from where its offset is (its start, when it was
    just opened): the inode that was opened is the one hashed, whatever its path names now."""
    var hasher = Sha256()
    var chunk = List[UInt8]()
    while True:
        var n = read_some(fd, chunk, CHUNK)
        if n == 0:
            break
        hasher.update(Span(chunk))
    var digest = Digest(fill=0)
    hasher.finalize_into(digest)
    return digest^
