# =============================================================================
# secret.mojo -- the secret of the operator API: the bearer token, read from a
# file that passes the server's own file rule.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/secret.rs.
#
# `read_token` reads the file and checks it each time it is called; when to
# call it is the caller's choice (the coordinator reads the operator token once,
# at start, so a rotated token needs a restart). `open_token` opens and checks
# the file now and reads it later, from the descriptor it keeps
# (the method `read` of `OpenToken`): `pxe serve` opens the root-only token file as root and
# reads it only once it has dropped to an unprivileged user. The token never
# appears in an error text. An error names the flag of the file, never its path
# or its content.
#
# The open is komira's `libc.trusted_open.open_trusted` (no symbolic link
# followed, no wait on a FIFO, every check made on the open descriptor) with the
# rule of a secret file: owned by this process's user, mode exactly 0600 or
# 0400. Rust's `std::io::ErrorKind` of an errno is written as Rust 1.95 does
# (`decode_error_kind` of library/std/src/sys/pal/unix/mod.rs and `ErrorKind`'s
# Display text of library/core/src/io/error.rs), with the errno numbers of the
# platform this is compiled for (Linux or macOS, chosen with
# `std.sys.info.CompilationTarget`).
#
# A regular file is read up to the size the fstat of its descriptor gives, never
# past it (Rust reads to the end of the file; the two differ only for a file
# that grows while it is read). A read error after the open, which Mojo's
# `RawFileDescriptor.read_bytes` raises as an `IOError`, is said as
# `uncategorized error`, the kind Rust gives an errno it does not map (an I/O
# error, EIO, is one of them).
# =============================================================================

from std.io import RawFileDescriptor
from std.sys.info import CompilationTarget

from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat
from libc.process_calls import geteuid
from libc.trusted_open import TrustError, TrustRefusal, TrustRule, open_trusted

# The shortest and longest token, as the server's `--api-token-file` takes it.
comptime _TOKEN_MIN: Int = 32
comptime _TOKEN_MAX: UInt64 = 4096
# The most one read asks for.
comptime _CHUNK: Int = 4096
# The most a limit can be: no limit beyond what the file holds.
comptime _NO_LIMIT: UInt64 = 0xFFFFFFFFFFFFFFFF

comptime TOKEN_FLAG: StaticString = "--token-file"
"""The flag that names the token file, which error texts name instead of its path."""

comptime UNCATEGORIZED: StaticString = "uncategorized error"
"""Rust's `ErrorKind::Uncategorized` text: an errno Rust maps to no kind, or a read error with no errno."""

comptime FILESYSTEM_LOOP: StaticString = "filesystem loop or indirection limit (e.g. symlink loop)"
"""Rust's `ErrorKind::FilesystemLoop` text: what opening a symbolic link without following it answers."""

comptime _WHY_NOT_REGULAR: StaticString = "it is not a regular file"
comptime _WHY_NOT_OWNED: StaticString = "it is not owned by the updater's user"
comptime _WHY_MODE: StaticString = "its mode must be 0600 or 0400"


def _pick(linux: Int, macos: Int) -> Int:
    """The errno number of the platform this is compiled for."""
    comptime if CompilationTarget.is_macos():
        return macos
    else:
        return linux


@fieldwise_init
struct _Kind(Copyable, Movable):
    """One errno of the platform and the Display text of the `ErrorKind` Rust decodes it to."""

    var code: Int
    var text: String


def _kinds() -> List[_Kind]:
    """Rust 1.95's `decode_error_kind` for the errnos of Linux and macOS, with `ErrorKind`'s Display text."""
    var t = List[_Kind]()
    t.append(_Kind(_pick(7, 7), "argument list too long"))  # E2BIG
    t.append(_Kind(_pick(98, 48), "address in use"))  # EADDRINUSE
    t.append(_Kind(_pick(99, 49), "address not available"))  # EADDRNOTAVAIL
    t.append(_Kind(_pick(16, 16), "resource busy"))  # EBUSY
    t.append(_Kind(_pick(103, 53), "connection aborted"))  # ECONNABORTED
    t.append(_Kind(_pick(111, 61), "connection refused"))  # ECONNREFUSED
    t.append(_Kind(_pick(104, 54), "connection reset"))  # ECONNRESET
    t.append(_Kind(_pick(35, 11), "deadlock"))  # EDEADLK
    t.append(_Kind(_pick(122, 69), "quota exceeded"))  # EDQUOT
    t.append(_Kind(_pick(17, 17), "entity already exists"))  # EEXIST
    t.append(_Kind(_pick(27, 27), "file too large"))  # EFBIG
    t.append(_Kind(_pick(113, 65), "host unreachable"))  # EHOSTUNREACH
    t.append(_Kind(_pick(4, 4), "operation interrupted"))  # EINTR
    t.append(_Kind(_pick(22, 22), "invalid input parameter"))  # EINVAL
    t.append(_Kind(_pick(21, 21), "is a directory"))  # EISDIR
    t.append(_Kind(_pick(40, 62), String(FILESYSTEM_LOOP)))  # ELOOP
    t.append(_Kind(_pick(2, 2), "entity not found"))  # ENOENT
    t.append(_Kind(_pick(12, 12), "out of memory"))  # ENOMEM
    t.append(_Kind(_pick(28, 28), "no storage space"))  # ENOSPC
    t.append(_Kind(_pick(38, 78), "unsupported"))  # ENOSYS
    t.append(_Kind(_pick(31, 31), "too many links"))  # EMLINK
    t.append(_Kind(_pick(36, 63), "invalid filename"))  # ENAMETOOLONG
    t.append(_Kind(_pick(100, 50), "network down"))  # ENETDOWN
    t.append(_Kind(_pick(101, 51), "network unreachable"))  # ENETUNREACH
    t.append(_Kind(_pick(107, 57), "not connected"))  # ENOTCONN
    t.append(_Kind(_pick(20, 20), "not a directory"))  # ENOTDIR
    t.append(_Kind(_pick(39, 66), "directory not empty"))  # ENOTEMPTY
    t.append(_Kind(_pick(32, 32), "broken pipe"))  # EPIPE
    t.append(_Kind(_pick(30, 30), "read-only filesystem or storage medium"))  # EROFS
    t.append(_Kind(_pick(29, 29), "seek on unseekable file"))  # ESPIPE
    t.append(_Kind(_pick(116, 70), "stale network file handle"))  # ESTALE
    t.append(_Kind(_pick(110, 60), "timed out"))  # ETIMEDOUT
    t.append(_Kind(_pick(26, 26), "executable file busy"))  # ETXTBSY
    t.append(_Kind(_pick(18, 18), "cross-device link or rename"))  # EXDEV
    t.append(_Kind(_pick(115, 36), "in progress"))  # EINPROGRESS
    t.append(_Kind(_pick(13, 13), "permission denied"))  # EACCES
    t.append(_Kind(_pick(1, 1), "permission denied"))  # EPERM
    t.append(_Kind(_pick(11, 35), "operation would block"))  # EAGAIN, EWOULDBLOCK
    return t^


def error_kind_text(code: Int) -> String:
    """The Display text of the `std::io::ErrorKind` Rust 1.95 decodes the errno `code` to, `uncategorized error` for an
    errno it maps to no kind."""
    var table = _kinds()
    for i in range(len(table)):
        if table[i].code == code:
            return table[i].text.copy()
    return String(UNCATEGORIZED)


@fieldwise_init
struct SecretErrorKind(Equatable, ImplicitlyCopyable, Movable):
    """Which of the three refusals a `SecretError` is: `IO` (the file could not be opened or read), `RULE` (it breaks
    the file rule) or `TOKEN` (it holds no token)."""

    var _kind: Int

    comptime IO = SecretErrorKind(0)
    comptime RULE = SecretErrorKind(1)
    comptime TOKEN = SecretErrorKind(2)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind


struct SecretError(Copyable, Equatable, Movable, Writable):
    """Why a secret file is refused. The text names the flag of the file and the rule it breaks, never its path or its
    content: `<flag>: <kind>` for `IO` (`kind` is the text of Rust's `ErrorKind`), `<flag>: <why>` for `RULE`, and `<flag>:
    it must hold one token of 32 to 4096 visible ASCII characters` for `TOKEN`."""

    var kind: SecretErrorKind
    var flag: String
    var detail: String
    """For `IO` the text of the `ErrorKind`, for `RULE` the part of the rule it breaks, for `TOKEN` empty."""

    def __init__(out self, kind: SecretErrorKind, var flag: String, var detail: String):
        self.kind = kind
        self.flag = flag^
        self.detail = detail^

    @staticmethod
    def io(flag: String, kind: String) -> Self:
        """The file of `flag` could not be opened or read: `kind` is the text of Rust's `ErrorKind`."""
        return Self(SecretErrorKind.IO, flag.copy(), kind.copy())

    @staticmethod
    def rule(flag: String, why: String) -> Self:
        """The file of `flag` is not a regular file owned by this process's user with mode 0600 or 0400."""
        return Self(SecretErrorKind.RULE, flag.copy(), why.copy())

    @staticmethod
    def token(flag: String) -> Self:
        """The file of `flag` does not hold one token of 32 to 4096 visible ASCII characters."""
        return Self(SecretErrorKind.TOKEN, flag.copy(), String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.flag == other.flag and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == SecretErrorKind.TOKEN:
            writer.write(self.flag, ": it must hold one token of 32 to 4096 visible ASCII characters")
        else:
            writer.write(self.flag, ": ", self.detail)


def euid() -> UInt32:
    """The effective user of this process."""
    return geteuid()


def file_rule(is_file: Bool, uid: UInt32, mode: Int, me: UInt32) -> Optional[String]:
    """The rule for the file itself: regular, owned by `me`, mode exactly 0600 or 0400. None keeps the rule; else the
    part of it that is broken."""
    if not is_file:
        return Optional[String](String(_WHY_NOT_REGULAR))
    if uid != me:
        return Optional[String](String(_WHY_NOT_OWNED))
    var bits = mode & 0o7777
    if bits != 0o600 and bits != 0o400:
        return Optional[String](String(_WHY_MODE))
    return None


def refusal_of(flag: String, e: TrustError) -> SecretError:
    """The `SecretError` of a file `open_trusted` refused: Rust's `file_rule` texts for the rule, and the `ErrorKind` of
    the errno for a call that failed."""
    if e.refusal == TrustRefusal.LINK:
        return SecretError.io(flag, String(FILESYSTEM_LOOP))
    if e.refusal == TrustRefusal.NOT_REGULAR:
        return SecretError.rule(flag, String(_WHY_NOT_REGULAR))
    if e.refusal == TrustRefusal.OWNER:
        return SecretError.rule(flag, String(_WHY_NOT_OWNED))
    if e.refusal == TrustRefusal.MODE:
        return SecretError.rule(flag, String(_WHY_MODE))
    if e.system:
        return SecretError.io(flag, error_kind_text(Int(e.system.value().code)))
    return SecretError.io(flag, String(UNCATEGORIZED))


def _open_secret(path: String, flag: String) raises SecretError -> OwnedFd:
    """The secret file at `path`, open, once it passes the file rule; the error names `flag`."""
    var fd: OwnedFd
    try:
        fd = open_trusted(path, TrustRule(owner=euid(), forbidden=0o7177, required=0o400))
    except e:
        raise refusal_of(flag, e)
    return fd^


def read_fd_limited(fd: Int, flag: String, limit: UInt64) raises SecretError -> List[UInt8]:
    """At most `limit` bytes of the descriptor `fd`, and one more (so that a longer file is seen to be too long); a
    `limit` of the largest `UInt64` means no limit beyond what the file holds. The bytes of a regular file are read up
    to the size its fstat gives and never past it; a descriptor of another kind is asked for the whole amount. An
    fstat that fails is `IO` with the kind of its errno; a read that fails is `IO` with the kind
    `uncategorized error`: Mojo's read has no errno to decode. The error names `flag`."""
    var want = limit
    if want != _NO_LIMIT:
        want += 1
    var facts: FileStat
    try:
        facts = fstat(Int32(fd))
    except e:
        raise SecretError.io(flag, error_kind_text(Int(e.code)))
    if facts.kind == FileKind.REGULAR and UInt64(facts.size) < want:
        want = UInt64(facts.size)
    var out = List[UInt8]()
    var source = RawFileDescriptor(Int32(fd))
    while UInt64(len(out)) < want:
        var room = want - UInt64(len(out))
        var ask = _CHUNK
        if room < UInt64(_CHUNK):
            ask = Int(room)
        var piece = List[UInt8](length=ask, fill=0)
        var got: Int
        try:
            got = Int(source.read_bytes(Span(piece)))
        except:
            raise SecretError.io(flag, String(UNCATEGORIZED))
        if got <= 0:
            break
        for i in range(got):
            out.append(piece[i])
    return out^


def read_secret(path: String, flag: String, limit: UInt64) raises SecretError -> List[UInt8]:
    """The bytes of a secret file that passes the file rule, at most `limit` of them (and one more, so that a longer
    file is seen to be too long). A `limit` of the largest `UInt64` means no limit beyond what the file holds. The
    error text names `flag`."""
    var fd = _open_secret(path, flag)
    var bytes = read_fd_limited(Int(fd.raw()), flag, limit)
    _ = fd^  # The descriptor stays open until the read is done: `raw()` lends its number, not its ownership.
    return bytes^


# --- the text of a token -----------------------------------------------------


def _char_len(lead: Int) -> Int:
    """The bytes of the UTF-8 character whose first byte is `lead` (valid UTF-8 only)."""
    if lead < 0x80:
        return 1
    if lead < 0xE0:
        return 2
    if lead < 0xF0:
        return 3
    return 4


def _is_utf8(bytes: List[UInt8]) -> Bool:
    """Whether `bytes` is UTF-8 as Rust's `String::from_utf8` takes it: no overlong form, no surrogate, nothing above
    U+10FFFF, no truncated or stray continuation byte."""
    var i = 0
    var n = len(bytes)
    while i < n:
        var lead = Int(bytes[i])
        if lead < 0x80:
            i += 1
            continue
        var need = 0
        var low = 0x80
        var high = 0xBF
        if lead >= 0xC2 and lead <= 0xDF:
            need = 1
        elif lead == 0xE0:
            need = 2
            low = 0xA0
        elif lead >= 0xE1 and lead <= 0xEC:
            need = 2
        elif lead == 0xED:
            need = 2
            high = 0x9F
        elif lead >= 0xEE and lead <= 0xEF:
            need = 2
        elif lead == 0xF0:
            need = 3
            low = 0x90
        elif lead >= 0xF1 and lead <= 0xF3:
            need = 3
        elif lead == 0xF4:
            need = 3
            high = 0x8F
        else:
            return False
        if i + need >= n:
            return False
        var second = Int(bytes[i + 1])
        if second < low or second > high:
            return False
        for k in range(2, need + 1):
            var b = Int(bytes[i + k])
            if b < 0x80 or b > 0xBF:
                return False
        i += need + 1
    return True


def _codepoint(bytes: List[UInt8], start: Int) -> Int:
    """The code point of the valid UTF-8 character that begins at `start`."""
    var lead = Int(bytes[start])
    var count = _char_len(lead)
    if count == 1:
        return lead
    var cp = lead & (0xFF >> (count + 1))
    for k in range(1, count):
        cp = (cp << 6) | (Int(bytes[start + k]) & 0x3F)
    return cp


def _is_space(cp: Int) -> Bool:
    """Rust's `char::is_whitespace`: Unicode's White_Space."""
    if cp == 0x20 or (cp >= 0x09 and cp <= 0x0D):
        return True
    if cp < 0x85:
        return False
    return (
        cp == 0x85
        or cp == 0xA0
        or cp == 0x1680
        or (cp >= 0x2000 and cp <= 0x200A)
        or cp == 0x2028
        or cp == 0x2029
        or cp == 0x202F
        or cp == 0x205F
        or cp == 0x3000
    )


def token_of(bytes: List[UInt8], flag: String) raises SecretError -> String:
    """The token the bytes of a token file hold: UTF-8, surrounding whitespace dropped, 32 to 4096 bytes of visible ASCII
    (the file itself at most 4096 bytes). Anything else is the `TOKEN` refusal of `flag`."""
    if not _is_utf8(bytes):
        raise SecretError.token(flag)
    var n = len(bytes)
    var start = 0
    while start < n and _is_space(_codepoint(bytes, start)):
        start += _char_len(Int(bytes[start]))
    var end = n
    while end > start:
        var at = end - 1
        while at > start and (Int(bytes[at]) & 0xC0) == 0x80:
            at -= 1
        if not _is_space(_codepoint(bytes, at)):
            break
        end = at
    if UInt64(n) > _TOKEN_MAX or end - start < _TOKEN_MIN:
        raise SecretError.token(flag)
    var token = String()
    for i in range(start, end):
        var b = Int(bytes[i])
        if b < 0x21 or b > 0x7E:
            raise SecretError.token(flag)
        token += chr(b)
    return token^


struct OpenToken(Movable, Writable):
    """A token file `open_token` opened and checked, not read yet. It writes `OpenToken` and nothing of the file."""

    var _fd: OwnedFd

    def __init__(out self, var fd: OwnedFd):
        self._fd = fd^

    def read(var self) raises SecretError -> String:
        """The token the file holds, as `read_token` takes it. `TOKEN` when it holds no token of 32 to 4096 visible
        ASCII characters; `IO` when it cannot be read."""
        var bytes = read_fd_limited(Int(self._fd.raw()), String(TOKEN_FLAG), _TOKEN_MAX)
        _ = self^  # The descriptor stays open until the read is done: `raw()` lends its number, not its ownership.
        return token_of(bytes, String(TOKEN_FLAG))

    def write_to(self, mut writer: Some[Writer]):
        writer.write("OpenToken")


def open_token(path: String) raises SecretError -> OpenToken:
    """The token file at `path`, opened and checked against the file rule of `read_token` now, against this process's
    user now, and read later by the method `read` of `OpenToken` from the descriptor it keeps, whatever user the process is by then.
    `IO`: the file cannot be opened; `RULE`: it breaks the file rule."""
    return OpenToken(_open_secret(path, String(TOKEN_FLAG)))


def read_token(path: String) raises SecretError -> String:
    """Read the token in the file at `path`: a regular file (not followed if it is a symlink, not opened if it is a
    FIFO) owned by this process's user with mode exactly 0600 or 0400, one token of visible ASCII, 32 bytes or more,
    surrounding whitespace dropped. The file is opened and checked on every call; nothing is cached. The error text
    names the flag and the rule, never the path or the content."""
    var opened = open_token(path)
    return opened^.read()
