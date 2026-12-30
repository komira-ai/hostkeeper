# =============================================================================
# authorized_keys.mojo -- the managed block of the login account's `authorized_keys`, and the file it is in.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/authorized_keys.rs: where the operator keys the coordinator sends are put in force
# (`operator-keys-v1`, `operator_keys`).
#
# The block: two whole lines, `BEGIN` and `END`, and between them the keys, one per line. `merged` gives a file's text with the
# block replaced by exactly the keys it is given and every other line kept byte for byte and in place; the empty set takes the
# block's lines away and nothing else. A file with no block gets one at its end. A file whose markers do not make one block (a
# `BEGIN` with no `END` after it, an `END` with no `BEGIN` before it, a second `BEGIN`) is refused (`BlockError`): the daemon never
# guesses which lines are its own. A marker line is compared without a trailing `\r`.
#
# The file: `put` makes `<home>/.ssh/authorized_keys` hold the block of a set. The file is read as bytes, not text, so a hand line
# that is not UTF-8 is kept like any other. Every step is made through a descriptor, never through a path twice: the home is opened
# (a link there is the account's home as the directory service says), `.ssh` is opened in it, and the file and the temporary are
# opened and renamed in `.ssh`, each with `NO_FOLLOW`.
#
#   1. The home must be a directory. `.ssh` is made, mode 0700 and the account's, when it is missing and the set is not empty; one
#      that is there must be a directory (not a link) the account owns (checked on the open descriptor), and its group and other
#      write bits are cleared on that descriptor.
#   2. `authorized_keys`, when there, must be a regular file (not a link; a pipe is not waited on). A file that already holds the
#      text, owned by the account's user and group with no group or other bits in its mode, is not written; a missing file and an
#      empty set make none.
#   3. Otherwise a new file in `.ssh`, mode 0600, the account's, written and synced, is renamed over the old one inside the `.ssh`
#      descriptor and `.ssh` is synced. No temporary file is left on any error.
#
# `held` says whether the file holds a block whose keys have a given digest, which the report of every heartbeat asks. It opens the
# same way, with `NO_FOLLOW`. Nothing here names a key in an error: an error names a path and what failed.
#
# Deviations from the Rust:
#   * `BlockError`, `KeysFileError` and `Put` are structs with a `kind` and `comptime` constants, as the other enums are;
#     `KeysFileError` keeps the path as a `String`, and the `io::Error` of its `Io` as the text (`why`) it writes.
#   * komira's `mkdirat` answers an existing name instead of failing, so that answer is raised as the `EEXIST` error Rust's call
#     gives; `.ssh` is synced with komira's `fdatasync` (komira has no `fsync`), as are the files.
#   * The group and other write bits of `.ssh` are cleared with `fchmod` on the descriptor, where Rust sets the permissions of the
#     file it holds: the same call.
# =============================================================================

from libc.at_calls import MkdirAnswer, OpenFlags, at_cwd, mkdirat, openat, renameat, unlinkat
from libc.file_calls import fchown
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat
from libc.sys_error import Errno, SysError

from hostkeeper_steps._sys import IoError, _fchmod, join, read_some
from hostkeeper_steps._text import is_utf8
from hostkeeper_wire.operator_keys import digest as _digest_of

from hostkeeper_daemon._sys import getpid, stat_fd, sync_fd, write_all_fd

from hostkeeper_daemon_ssh.login_account import Account

comptime BEGIN = "# BEGIN hostkeeper operator keys: hostkeeper replaces this block; add keys by hand outside it"
"""The line that starts the managed block."""
comptime END = "# END hostkeeper operator keys"
"""The line that ends the managed block."""
comptime FILE = "authorized_keys"
"""The file in `.ssh`."""
comptime SSH_DIR = ".ssh"
"""The directory of the account's home."""
comptime TEMPORARY = "hostkeeper-authorized-keys"
"""The name the temporary file starts with."""

comptime _READ_CHUNK: Int = 65536
"""How many bytes one read of the file asks for."""


struct BlockError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a file's block is not one managed block of keys. Lines are counted from 1."""

    comptime NO_END: Int = 0
    """A `BEGIN` with no `END` after it; `line` is the `BEGIN`'s."""
    comptime END_WITHOUT_BEGIN: Int = 1
    """An `END` with no `BEGIN` before it, or after a block that is whole; `line` is the `END`'s."""
    comptime SECOND_BEGIN: Int = 2
    """A `BEGIN` while a block is open or after one that is whole; `line` is the second `BEGIN`'s."""
    comptime KEY_NOT_TEXT: Int = 3
    """A line between the markers that is not UTF-8, so not a key of any set (only `block_keys` says so)."""

    var kind: Int
    var line: Int

    def __init__(out self, kind: Int, line: Int):
        self.kind = kind
        self.line = line

    @staticmethod
    def no_end(begin: Int) -> Self:
        """A block that begins at line `begin` and has no end line."""
        return Self(Self.NO_END, begin)

    @staticmethod
    def end_without_begin(line: Int) -> Self:
        """An end line, `line`, of a block that was not begun."""
        return Self(Self.END_WITHOUT_BEGIN, line)

    @staticmethod
    def second_begin(line: Int) -> Self:
        """A second begin line, `line`."""
        return Self(Self.SECOND_BEGIN, line)

    @staticmethod
    def key_not_text(line: Int) -> Self:
        """A line `line` of the block that is not text."""
        return Self(Self.KEY_NOT_TEXT, line)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.line == other.line

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NO_END:
            writer.write("the block that begins at line ", self.line, " has no end line")
        elif self.kind == Self.END_WITHOUT_BEGIN:
            writer.write("line ", self.line, " ends a block that was not begun")
        elif self.kind == Self.SECOND_BEGIN:
            writer.write("line ", self.line, " begins a second block")
        else:
            writer.write("line ", self.line, " of the block is not text")


struct KeysFileError(Copyable, Movable, Writable):
    """Why `put` wrote nothing."""

    comptime NOT_A_DIRECTORY: Int = 0
    """A path that must be a directory is not one (a link included)."""
    comptime NOT_OWNED: Int = 1
    """`.ssh` belongs to another account; `owner` is its user, `expected` the account's."""
    comptime NOT_A_FILE: Int = 2
    """`authorized_keys` is not a regular file (a link, a directory, a pipe)."""
    comptime BLOCK: Int = 3
    """The file's markers do not make one block; the file is as it was; `block` says why."""
    comptime IO: Int = 4
    """A filesystem call failed; `why` is the error's text."""

    var kind: Int
    var path: String
    var owner: UInt32
    var expected: UInt32
    var block: Optional[BlockError]
    var why: String

    def __init__(
        out self, kind: Int, path: String, owner: UInt32, expected: UInt32, block: Optional[BlockError], why: String
    ):
        self.kind = kind
        self.path = path.copy()
        self.owner = owner
        self.expected = expected
        self.block = block.copy()
        self.why = why.copy()

    @staticmethod
    def not_a_directory(path: String) -> Self:
        """`path` must be a directory and is not."""
        return Self(Self.NOT_A_DIRECTORY, path, 0, 0, None, String())

    @staticmethod
    def not_owned(path: String, owner: UInt32, expected: UInt32) -> Self:
        """`path` is owned by user `owner`, not by `expected`."""
        return Self(Self.NOT_OWNED, path, owner, expected, None, String())

    @staticmethod
    def not_a_file(path: String) -> Self:
        """`path` is not a regular file."""
        return Self(Self.NOT_A_FILE, path, 0, 0, None, String())

    @staticmethod
    def in_block(path: String, source: BlockError) -> Self:
        """The markers of the file `path` do not make one block."""
        return Self(Self.BLOCK, path, 0, 0, Optional[BlockError](source), String())

    @staticmethod
    def io(path: String, source: IoError) -> Self:
        """A filesystem call on `path` failed with `source`."""
        return Self(Self.IO, path, 0, 0, None, String(source))

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_A_DIRECTORY:
            writer.write(self.path, " is not a directory")
        elif self.kind == Self.NOT_OWNED:
            writer.write(
                self.path,
                " is owned by user ",
                self.owner,
                ", not by the login account's user ",
                self.expected,
            )
        elif self.kind == Self.NOT_A_FILE:
            writer.write(self.path, " is not a regular file")
        elif self.kind == Self.BLOCK:
            writer.write(self.path, ": ")
            if self.block:
                writer.write(self.block.value())
        else:
            writer.write(self.path, ": ", self.why)


struct Put(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What `put` did."""

    comptime WRITTEN = Put(0)
    """The file was made or replaced."""
    comptime UNCHANGED = Put(1)
    """The file held the block already, as it should be owned, and was not written."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == 0:
            writer.write("Written")
        else:
            writer.write("Unchanged")


def _is_line(text: Span[UInt8, _], lo: Int, hi: Int, marker: String) -> Bool:
    """Whether the bytes `lo` to `hi` of `text` are the marker line `marker`, compared without its line ending: `"\\n"` and then a
    `"\\r"`."""
    var end = hi
    if end > lo and text[end - 1] == UInt8(ord("\n")):
        end -= 1
    if end > lo and text[end - 1] == UInt8(ord("\r")):
        end -= 1
    var want = marker.as_bytes()
    if end - lo != len(want):
        return False
    for i in range(len(want)):
        if text[lo + i] != want[i]:
            return False
    return True


struct _Scanned(Copyable, Movable):
    """A text read as lines, and where its block is."""

    var bounds: List[Int]
    """Line `i` is the bytes `bounds[i]` to `bounds[i + 1]`, its line ending included."""
    var has_block: Bool
    var begin: Int
    """The index of the block's `BEGIN` line."""
    var end: Int
    """The index of the block's `END` line."""

    def __init__(out self, var bounds: List[Int], has_block: Bool, begin: Int, end: Int):
        self.bounds = bounds^
        self.has_block = has_block
        self.begin = begin
        self.end = end


def _scan(text: Span[UInt8, _]) raises BlockError -> _Scanned:
    """`text` as its lines and where the block is in them."""
    var bounds = List[Int]()
    bounds.append(0)
    for i in range(len(text)):
        if text[i] == UInt8(ord("\n")):
            bounds.append(i + 1)
    if bounds[len(bounds) - 1] != len(text):
        bounds.append(len(text))
    var count = len(bounds) - 1
    var begin_text = String(BEGIN)
    var end_text = String(END)
    var begun = -1
    var has_block = False
    var block_begin = 0
    var block_end = 0
    for index in range(count):
        var number = index + 1
        if _is_line(text, bounds[index], bounds[index + 1], begin_text):
            if begun >= 0 or has_block:
                raise BlockError.second_begin(number)
            begun = index
        elif _is_line(text, bounds[index], bounds[index + 1], end_text):
            if begun < 0:
                raise BlockError.end_without_begin(number)
            block_begin = begun
            block_end = index
            has_block = True
            begun = -1
    if begun >= 0:
        raise BlockError.no_end(begun + 1)
    return _Scanned(bounds^, has_block, block_begin, block_end)


def _append_text(mut out: List[UInt8], text: String):
    """Appends the bytes of `text` to `out`."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        out.append(bytes[i])


def _append_range(mut out: List[UInt8], text: Span[UInt8, _], lo: Int, hi: Int):
    """Appends the bytes `lo` to `hi` of `text` to `out`."""
    for i in range(lo, hi):
        out.append(text[i])


def _append_block(mut out: List[UInt8], keys: List[String]):
    """Appends the text of the block of `keys`: its two markers and a line for each key."""
    _append_text(out, String(BEGIN))
    out.append(UInt8(ord("\n")))
    for i in range(len(keys)):
        _append_text(out, keys[i])
        out.append(UInt8(ord("\n")))
    _append_text(out, String(END))
    out.append(UInt8(ord("\n")))


def merged(current: Span[UInt8, _], keys: List[String]) raises BlockError -> List[UInt8]:
    """`current` with its block replaced by `keys`, one per line between the markers, and every other line kept byte for byte and in
    place, whatever its bytes. With no block and keys, the block is added at the end, after a newline when the text does not end
    with one; with no keys the block's lines are taken away, and a text with no block is given back as it is.

    Raises `BlockError` when the markers of `current` do not make one block."""
    var scanned = _scan(current)
    var out = List[UInt8]()
    if scanned.has_block:
        _append_range(out, current, 0, scanned.bounds[scanned.begin])
        if len(keys) != 0:
            _append_block(out, keys)
        _append_range(out, current, scanned.bounds[scanned.end + 1], len(current))
        return out^
    _append_range(out, current, 0, len(current))
    if len(keys) == 0:
        return out^
    if len(out) != 0 and out[len(out) - 1] != UInt8(ord("\n")):
        out.append(UInt8(ord("\n")))
    _append_block(out, keys)
    return out^


def block_keys(current: Span[UInt8, _]) raises BlockError -> List[String]:
    """The keys of `current`'s block, one per line as written (a trailing `\\r` is part of a key's line, so a block written with it
    holds no set the daemon sent); none when there is no block.

    Raises `BlockError` when the markers of `current` do not make one block, or a line of the block is not UTF-8."""
    var scanned = _scan(current)
    var out = List[String]()
    if not scanned.has_block:
        return out^
    for index in range(scanned.begin + 1, scanned.end):
        var lo = scanned.bounds[index]
        var hi = scanned.bounds[index + 1]
        if hi > lo and current[hi - 1] == UInt8(ord("\n")):
            hi -= 1
        var line = current[lo:hi]
        if not is_utf8(line):
            raise BlockError.key_not_text(index + 1)
        out.append(String(unsafe_from_utf8=line))
    return out^


def _io_of(error: SysError) -> IoError:
    """The `io::Error` of a failed komira call."""
    return IoError.os(Int(error.code))


def _open_dir(dir: Int32, name: String) raises SysError -> OwnedFd:
    """The directory `name` of `dir`, followed when it is a link: it is the account's home as the directory service says."""
    return openat(dir, name, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY)


def _open_ssh(home: OwnedFd) raises SysError -> OwnedFd:
    """The directory `.ssh` of `home`, never through a link."""
    return openat(home.raw(), SSH_DIR, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY | OpenFlags.NO_FOLLOW)


def _open_file(dir: OwnedFd) raises SysError -> OwnedFd:
    """The file in `dir`, never through a link and without waiting on a pipe."""
    return openat(dir.raw(), FILE, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK)


def _open_error(error: SysError, path: String, refused: Int) -> KeysFileError:
    """What a failed open of `path` is: `refused` (`NOT_A_DIRECTORY` or `NOT_A_FILE`) when the name is a link or not a directory,
    else the call's error."""
    if error.errno == Errno.ELOOP or error.errno == Errno.ENOTDIR:
        if refused == KeysFileError.NOT_A_DIRECTORY:
            return KeysFileError.not_a_directory(path)
        return KeysFileError.not_a_file(path)
    return KeysFileError.io(path, _io_of(error))


def _make_ssh(home: OwnedFd, account: Account) raises IoError -> OwnedFd:
    """Makes `.ssh` in `home`, mode 0700 and the account's, and opens it."""
    var answer: MkdirAnswer
    try:
        answer = mkdirat(home.raw(), SSH_DIR, 0o700)
    except e:
        raise _io_of(e)
    if answer == MkdirAnswer.EXISTS:
        raise IoError.os(17)
    var dir: OwnedFd
    try:
        dir = _open_ssh(home)
    except e:
        raise _io_of(e)
    try:
        fchown(dir.raw(), account.uid, account.gid)
    except e:
        raise _io_of(e)
    return dir^


def _ssh_dir(home: OwnedFd, account: Account, keys: List[String], dir_path: String) raises KeysFileError -> Optional[OwnedFd]:
    """`.ssh` of `home` opened; made when it is missing and `keys` is not empty; none when it is missing and `keys` is empty."""
    try:
        return Optional[OwnedFd](_open_ssh(home))
    except e:
        if e.errno != Errno.ENOENT:
            raise _open_error(e, dir_path, KeysFileError.NOT_A_DIRECTORY)
    if len(keys) == 0:
        return None
    try:
        return Optional[OwnedFd](_make_ssh(home, account))
    except e:
        raise KeysFileError.io(dir_path, e)


def _read_all(fd: OwnedFd) raises IoError -> List[UInt8]:
    """All the bytes of the open file `fd`."""
    var out = List[UInt8]()
    var chunk = List[UInt8]()
    while True:
        var n = read_some(fd, chunk, _READ_CHUNK)
        if n == 0:
            break
        for i in range(n):
            out.append(chunk[i])
    return out^


def _open_target(dir: OwnedFd, target: String) raises KeysFileError -> Optional[OwnedFd]:
    """The file in `dir` opened; none when it is not there."""
    try:
        return Optional[OwnedFd](_open_file(dir))
    except e:
        if e.errno == Errno.ENOENT:
            return None
        raise _open_error(e, target, KeysFileError.NOT_A_FILE)


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    """Whether the two lists hold the same bytes."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def put(account: Account, keys: List[String]) raises KeysFileError -> Put:
    """Makes `<home>/.ssh/authorized_keys` of `account` hold the block of `keys`, as the file header's steps say.

    Raises `KeysFileError`; the file is as it was."""
    var home_path = account.home.copy()
    var home: OwnedFd
    try:
        home = _open_dir(at_cwd(), home_path)
    except e:
        raise _open_error(e, home_path, KeysFileError.NOT_A_DIRECTORY)
    var dir_path = join(home_path, String(SSH_DIR))
    var opened = _ssh_dir(home, account, keys, dir_path)
    if not opened:
        return Put.UNCHANGED
    var dir = opened.take()
    var meta: FileStat
    try:
        meta = stat_fd(dir)
    except e:
        raise KeysFileError.io(dir_path, e)
    if meta.uid != account.uid:
        raise KeysFileError.not_owned(dir_path, meta.uid, account.uid)
    var mode = meta.mode & 0o7777
    if mode & 0o022 != 0:
        try:
            _fchmod(dir, mode & ~0o022)
        except e:
            raise KeysFileError.io(dir_path, e)
    var target = join(dir_path, String(FILE))
    var current = List[UInt8]()
    var existing = False
    var file_uid = UInt32(0)
    var file_gid = UInt32(0)
    var file_mode = 0
    var file = _open_target(dir, target)
    if file:
        var fd = file.take()
        var fmeta: FileStat
        try:
            fmeta = stat_fd(fd)
        except e:
            raise KeysFileError.io(target, e)
        if fmeta.kind != FileKind.REGULAR:
            raise KeysFileError.not_a_file(target)
        try:
            current = _read_all(fd)
        except e:
            raise KeysFileError.io(target, e)
        existing = True
        file_uid = fmeta.uid
        file_gid = fmeta.gid
        file_mode = fmeta.mode
    var text: List[UInt8]
    try:
        text = merged(Span(current), keys)
    except e:
        raise KeysFileError.in_block(target, e)
    var unchanged: Bool
    if existing:
        unchanged = (
            _same(text, current) and file_uid == account.uid and file_gid == account.gid and (file_mode & 0o077) == 0
        )
    else:
        unchanged = len(keys) == 0
    if unchanged:
        return Put.UNCHANGED
    try:
        _replace(dir, text, account)
    except e:
        raise KeysFileError.io(target, e)
    return Put.WRITTEN


def _unlink(dir: OwnedFd, name: String) raises IoError:
    """Removes `name` from `dir`; a name that is not there is fine."""
    try:
        unlinkat(dir.raw(), name, False)
    except e:
        if e.errno != Errno.ENOENT:
            raise _io_of(e)


def _create_temporary(dir: OwnedFd, name: String) raises IoError -> OwnedFd:
    """A new file `name` in `dir`, mode 0600, never through a link."""
    try:
        return openat(
            dir.raw(),
            name,
            OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE | OpenFlags.NO_FOLLOW,
            0o600,
        )
    except e:
        raise _io_of(e)


def _fill_temporary(dir: OwnedFd, fd: OwnedFd, name: String, text: List[UInt8], account: Account) raises IoError:
    """Gives the temporary to the account, writes and syncs it, and renames it over the file."""
    try:
        fchown(fd.raw(), account.uid, account.gid)
    except e:
        raise _io_of(e)
    write_all_fd(fd, Span(text))
    sync_fd(fd)
    try:
        renameat(dir.raw(), name, dir.raw(), String(FILE))
    except e:
        raise _io_of(e)


def _replace(dir: OwnedFd, text: List[UInt8], account: Account) raises IoError:
    """Makes the file in `dir` hold `text`, mode 0600 and the account's, through a temporary file of `dir` that is removed on any
    error."""
    var name = "." + String(TEMPORARY) + "." + String(getpid()) + ".tmp"
    _unlink(dir, name)
    var fd = _create_temporary(dir, name)
    try:
        _fill_temporary(dir, fd, name, text, account)
    except e:
        try:
            _unlink(dir, name)
        except:
            pass
        raise e^
    sync_fd(dir)


def _file_bytes(account: Account) -> Optional[List[UInt8]]:
    """The bytes of the account's file when it is as `held` needs it, and no bytes when there is no file; none when it is not."""
    var home: OwnedFd
    try:
        home = _open_dir(at_cwd(), account.home)
    except:
        return None
    var dir: OwnedFd
    try:
        dir = _open_ssh(home)
    except e:
        if e.errno == Errno.ENOENT:
            return Optional[List[UInt8]](List[UInt8]())
        return None
    try:
        if stat_fd(dir).uid != account.uid:
            return None
    except:
        return None
    var file: OwnedFd
    try:
        file = _open_file(dir)
    except e:
        if e.errno == Errno.ENOENT:
            return Optional[List[UInt8]](List[UInt8]())
        return None
    try:
        var meta = stat_fd(file)
        var sound = meta.kind == FileKind.REGULAR and meta.uid == account.uid and (meta.mode & 0o077) == 0
        if not sound:
            return None
        return Optional[List[UInt8]](_read_all(file))
    except:
        return None


def held(account: Account, digest: String) -> Bool:
    """Whether the login account's file holds a block whose keys have the digest `digest` (`operator_keys.digest`) as the
    account's own: `.ssh` a directory (not a link) of the account's user, the file, when there, a regular file of that user with no
    group or other bits in its mode, both opened through descriptors with `NO_FOLLOW`. A missing file holds the empty set. Anything
    that cannot be read, markers that do not make one block, and a key line that is not UTF-8 are not held."""
    var bytes = _file_bytes(account)
    if not bytes:
        return False
    try:
        var keys = block_keys(Span(bytes.value()))
        return _digest_of(keys) == digest
    except:
        return False
