# =============================================================================
# update_account.mojo -- the account the Mac updates itself as: the file that names it, read with every check.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/update_account.rs, its reader. A Mac's macOS update needs an administrator account with
# a Secure Token: the bootstrap writes the account's name and password to `UPDATE_ACCOUNT_FILE` (root's, mode 0600), and the
# daemon's maintenance reads them there. `UpdateAccount.read(...)` opens the file without following a link, then checks the open file
# and not the name: a regular file, owned by the uid it is told to want, of mode exactly 0600, of at most `MAX_BYTES`. The text is
# lines of `key=value`: `name` once and `password` once, blank lines ignored, the value the rest of its line after the first `=`,
# byte for byte. A name is ASCII letters, digits, `_`, `.` and `-`, and does not start with `-`.
#
# No error holds a byte of the file: a fault of a line names its number, and the password is `Password(withheld)` wherever it is
# written.
#
# Deviations from the Rust:
#   * The password is a list of bytes (`Password`), as the file's value is, which it writes as `Password(withheld)`.
#   * `UpdateAccountError` is one struct with the path and a `Problem` struct of a kind and the fields of every case; its text is the
#     Rust's `Display`, and `Unreadable` writes the words of the Rust `ErrorKind` for the kinds that `IoError` has.
#   * `UpdateAccount.run(...)` is the update call: the password and a newline on the standard input of a `StdinRun`, the line said
#     through a `Say` where the Rust gave a `Log`; `StdinRun` is `hostkeeper_launchd.stdin_process`.
# Not ported: nothing.
# =============================================================================

from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat

from hostkeeper_daemon_mac.say import Say
from hostkeeper_launchd.launchctl import LaunchctlOutput
from hostkeeper_launchd.stdin_process import StdinError, StdinRun, run_ok
from hostkeeper_steps._sys import IoError, fstat_fd, open_nofollow, read_some

comptime UPDATE_ACCOUNT_FILE = "/Library/Application Support/hostkeeper/update-account"
"""Where a Mac keeps its update account."""
comptime ROOT_UID: UInt32 = 0
"""The uid the daemon wants the file to belong to."""
comptime MODE: Int = 0o600
"""The mode the file must have, exactly."""
comptime MAX_BYTES: Int = 4096
"""The most the file may hold."""


struct Password(Copyable, Movable, Writable):
    """A password: bytes the file holds, written as `Password(withheld)`."""

    var _bytes: List[UInt8]

    def __init__(out self, var bytes: List[UInt8]):
        self._bytes = bytes^

    def expose(self) -> List[UInt8]:
        """The bytes, for the one place they go."""
        return self._bytes.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Password(withheld)")


struct LineFault(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What is wrong with a line."""

    comptime NOT_KEY_VALUE = LineFault(0)
    comptime UNKNOWN_KEY = LineFault(1)
    comptime REPEATED = LineFault(2)
    comptime BAD_NAME = LineFault(3)
    comptime EMPTY_PASSWORD = LineFault(4)

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == 0:
            writer.write("is not key=value")
        elif self.kind == 1:
            writer.write("has a key other than name and password")
        elif self.kind == 2:
            writer.write("repeats a key")
        elif self.kind == 3:
            writer.write("has a name that is not an account name")
        else:
            writer.write("has an empty password")


def _kind_words(kind: Int) -> String:
    """The words of the Rust `ErrorKind` of an `IoError` kind."""
    if kind == IoError.NOT_FOUND:
        return "entity not found"
    if kind == IoError.PERMISSION_DENIED:
        return "permission denied"
    if kind == IoError.ALREADY_EXISTS:
        return "entity already exists"
    if kind == IoError.INVALID_INPUT:
        return "invalid input parameter"
    if kind == IoError.INVALID_DATA:
        return "invalid data"
    if kind == IoError.INVALID_FILENAME:
        return "invalid filename"
    if kind == IoError.IS_A_DIRECTORY:
        return "is a directory"
    if kind == IoError.NOT_A_DIRECTORY:
        return "not a directory"
    return "other error"


struct Problem(Copyable, Equatable, Movable, Writable):
    """Why the file was refused."""

    comptime MISSING: Int = 0
    comptime LINK: Int = 1
    comptime NOT_REGULAR: Int = 2
    comptime OWNER: Int = 3
    comptime MODE_WRONG: Int = 4
    comptime TOO_LARGE: Int = 5
    comptime UNREADABLE: Int = 6
    comptime NO_NAME: Int = 7
    comptime NO_PASSWORD: Int = 8
    comptime LINE: Int = 9

    var kind: Int
    var found: UInt32
    """`OWNER`: the uid of the file."""
    var wanted: UInt32
    """`OWNER`: the uid wanted."""
    var mode: Int
    """`MODE_WRONG`: the file's mode bits."""
    var io_kind: Int
    """`UNREADABLE`: the `IoError` kind."""
    var line: Int
    """`LINE`: the line's number, from 1."""
    var fault: LineFault
    """`LINE`: what is wrong with it."""

    def __init__(out self, error: IoError):
        """The problem an I/O error of reading the file is: missing, a link (`ELOOP`), or unreadable for its kind."""
        self = Self(Self.UNREADABLE)
        if error.kind == IoError.NOT_FOUND:
            self.kind = Self.MISSING
        elif error.is_link_loop():
            self.kind = Self.LINK
        else:
            self.io_kind = error.kind

    def __init__(out self, kind: Int):
        self.kind = kind
        self.found = 0
        self.wanted = 0
        self.mode = 0
        self.io_kind = 0
        self.line = 0
        self.fault = LineFault.NOT_KEY_VALUE

    @staticmethod
    def of_line(line: Int, fault: LineFault) -> Self:
        var out = Self(Self.LINE)
        out.line = line
        out.fault = fault
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.found == other.found
            and self.wanted == other.wanted
            and self.mode == other.mode
            and self.io_kind == other.io_kind
            and self.line == other.line
            and self.fault == other.fault
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.MISSING:
            writer.write("is missing")
        elif self.kind == Self.LINK:
            writer.write("is a symbolic link")
        elif self.kind == Self.NOT_REGULAR:
            writer.write("is not a regular file")
        elif self.kind == Self.OWNER:
            writer.write("is owned by uid ", self.found, ", not uid ", self.wanted)
        elif self.kind == Self.MODE_WRONG:
            var octal = String()
            var value = self.mode
            if value == 0:
                octal = "0"
            while value > 0:
                var prefixed = String(value % 8) + octal
                octal = prefixed^
                value = value // 8
            while octal.byte_length() < 4:
                var prefixed = "0" + octal
                octal = prefixed^
            writer.write("has mode ", octal, ", not 0600")
        elif self.kind == Self.TOO_LARGE:
            writer.write("is larger than ", MAX_BYTES, " bytes")
        elif self.kind == Self.UNREADABLE:
            writer.write("could not be read: ", _kind_words(self.io_kind))
        elif self.kind == Self.NO_NAME:
            writer.write("has no name line")
        elif self.kind == Self.NO_PASSWORD:
            writer.write("has no password line")
        else:
            writer.write("line ", self.line, " ", self.fault)


struct UpdateAccountError(Copyable, Equatable, Movable, Writable):
    """The file was refused: where it is and why."""

    var path: String
    var problem: Problem

    def __init__(out self, path: String, var problem: Problem):
        self.path = path.copy()
        self.problem = problem^

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.problem == other.problem

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("the update-account file ", self.path, " ", self.problem)


def _is_name_byte(b: UInt8) -> Bool:
    return (
        (b >= 0x30 and b <= 0x39)
        or (b >= 0x41 and b <= 0x5A)
        or (b >= 0x61 and b <= 0x7A)
        or b == UInt8(ord("_"))
        or b == UInt8(ord("."))
        or b == UInt8(ord("-"))
    )


def _account_name(name: List[UInt8]) -> Bool:
    """Whether `name` is an account name: not empty, no leading `-`, ASCII letters, digits, `_`, `.` and `-`."""
    if len(name) == 0 or name[0] == UInt8(ord("-")):
        return False
    for b in name:
        if not _is_name_byte(b):
            return False
    return True


def _is(bytes: List[UInt8], word: String) -> Bool:
    var expected = word.as_bytes()
    if len(bytes) != len(expected):
        return False
    for i in range(len(bytes)):
        if bytes[i] != expected[i]:
            return False
    return True


struct _Parsed(Movable):
    var name: String
    var password: List[UInt8]

    def __init__(out self, var name: String, var password: List[UInt8]):
        self.name = name^
        self.password = password^


def _parse(bytes: List[UInt8]) raises Problem -> _Parsed:
    """The name and the password of the file's text."""
    var name = Optional[List[UInt8]]()
    var password = Optional[List[UInt8]]()
    var line_no = 0
    var start = 0
    var n = len(bytes)
    while start <= n:
        var end = start
        while end < n and bytes[end] != UInt8(ord("\n")):
            end += 1
        line_no += 1
        if end > start:
            var eq = start
            while eq < end and bytes[eq] != UInt8(ord("=")):
                eq += 1
            if eq == end:
                raise Problem.of_line(line_no, LineFault.NOT_KEY_VALUE)
            var key = List[UInt8]()
            for i in range(start, eq):
                key.append(bytes[i])
            var value = List[UInt8]()
            for i in range(eq + 1, end):
                value.append(bytes[i])
            if _is(key, "name"):
                if not _account_name(value):
                    raise Problem.of_line(line_no, LineFault.BAD_NAME)
                if name:
                    raise Problem.of_line(line_no, LineFault.REPEATED)
                name = Optional[List[UInt8]](value^)
            elif _is(key, "password"):
                if len(value) == 0:
                    raise Problem.of_line(line_no, LineFault.EMPTY_PASSWORD)
                if password:
                    raise Problem.of_line(line_no, LineFault.REPEATED)
                password = Optional[List[UInt8]](value^)
            else:
                raise Problem.of_line(line_no, LineFault.UNKNOWN_KEY)
        start = end + 1
    if not name:
        raise Problem(Problem.NO_NAME)
    if not password:
        raise Problem(Problem.NO_PASSWORD)
    var name_bytes = name.take()
    return _Parsed(String(unsafe_from_utf8=Span(name_bytes)), password.take())


def _read_checked(path: String, owner: UInt32) raises Problem -> List[UInt8]:
    """The bytes of the file, once the open file is a regular file of `owner`, of mode 0600, of at most `MAX_BYTES`."""
    var fd: OwnedFd
    var stat: FileStat
    try:
        fd = open_nofollow(path, True)
        stat = fstat_fd(fd)
    except io:
        raise Problem(io)
    if stat.kind != FileKind.REGULAR:
        raise Problem(Problem.NOT_REGULAR)
    if stat.uid != owner:
        var wrong = Problem(Problem.OWNER)
        wrong.found = stat.uid
        wrong.wanted = owner
        raise wrong^
    if stat.mode != MODE:
        var wrong = Problem(Problem.MODE_WRONG)
        wrong.mode = stat.mode
        raise wrong^
    var bytes = List[UInt8]()
    try:
        var chunk = List[UInt8]()
        while len(bytes) <= MAX_BYTES:
            var got = read_some(fd, chunk, MAX_BYTES + 1 - len(bytes))
            if got == 0:
                break
            for i in range(got):
                bytes.append(chunk[i])
    except io:
        raise Problem(io)
    if len(bytes) > MAX_BYTES:
        raise Problem(Problem.TOO_LARGE)
    return bytes^


struct UpdateAccount(Copyable, Movable, Writable):
    """The account the Mac updates itself as."""

    var _name: String
    var _password: Password

    def __init__(out self, var name: String, var password: Password):
        self._name = name^
        self._password = password^

    @staticmethod
    def read(path: String, owner: UInt32) raises UpdateAccountError -> Self:
        """The account `path` names, once the file passes every check: a link, a file that is not regular, one of another owner or
        mode, or one too large is refused, and so is a file with a fault in a line, or with no name or no password."""
        try:
            var bytes = _read_checked(path, owner)
            var parsed = _parse(bytes)
            return Self(parsed.name.copy(), Password(parsed.password.copy()))
        except problem:
            raise UpdateAccountError(path, problem^)

    def name(self) -> String:
        """The account's name."""
        return self._name.copy()

    def password(self) -> List[UInt8]:
        """The account's password, for the one place it goes."""
        return self._password.expose()

    def write_to(self, mut writer: Some[Writer]):
        writer.write('UpdateAccount { name: "', self._name, '", password: Password(withheld) }')

    def run[
        R: StdinRun, S: Say
    ](self, runner: R, step: String, args: List[String], say: S) raises StdinError -> LaunchctlOutput:
        """The update call: runs `args` through `runner` with the password and a newline on its standard input, and says one line,
        which names `step` and the exit code alone. An exit code other than 0 is an error (`run_ok`)."""
        var input = self._password.expose()
        input.append(UInt8(10))
        try:
            var output = run_ok(runner, step, args, input)
            say.say(step + ": exited with code 0")
            return output^
        except error:
            say.say(String(error))
            raise error^
