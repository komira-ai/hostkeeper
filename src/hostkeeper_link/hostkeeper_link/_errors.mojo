# =============================================================================
# _errors.mojo -- the failure texts of komira's network and TLS layers, said in
# the vocabulary of the Rust crate.
# =============================================================================
#
# Not a port of one Rust file. The Rust link reports a failed call as an
# `io::ErrorKind` (`LinkError::Transport`), and Rust's `Display` of an
# `ErrorKind` is the word of its kind (since Rust 1.83). komira raises text, so
# `ErrorKind` here is the closed set of kinds the link tells apart, with the
# Rust words, and `kind_of_failure` reads a komira failure text as one of them.
# `is_certificate_refusal` is a rule on the text of a TLS handshake failure:
# komira's TLS client raises no typed verify failure, so a handshake that failed
# and whose message names a certificate is a refusal of the peer's certificate.
#
# Private to the package: the modules of the link import it, nothing else does.
# =============================================================================

from std.sys.info import CompilationTarget

from hostkeeper_steps._sys import IoError


def _by_platform(linux: Int, macos: Int) -> Int:
    """`linux` on Linux, `macos` on a Mac: an error number the two number differently."""
    comptime if CompilationTarget.is_macos():
        return macos
    else:
        return linux


struct ErrorKind(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The `io::ErrorKind` of a failed call, with the `Display` words of Rust 1.83 and after."""

    var _value: Int

    comptime NOT_FOUND = ErrorKind(0)
    """`entity not found`."""
    comptime PERMISSION_DENIED = ErrorKind(1)
    """`permission denied`."""
    comptime CONNECTION_REFUSED = ErrorKind(2)
    """`connection refused`."""
    comptime CONNECTION_RESET = ErrorKind(3)
    """`connection reset`."""
    comptime CONNECTION_ABORTED = ErrorKind(4)
    """`connection aborted`."""
    comptime NOT_CONNECTED = ErrorKind(5)
    """`not connected`."""
    comptime BROKEN_PIPE = ErrorKind(6)
    """`broken pipe`."""
    comptime TIMED_OUT = ErrorKind(7)
    """`timed out`."""
    comptime UNEXPECTED_EOF = ErrorKind(8)
    """`unexpected end of file`."""
    comptime INVALID_DATA = ErrorKind(9)
    """`invalid data`."""
    comptime UNSUPPORTED = ErrorKind(10)
    """`unsupported`."""
    comptime OTHER = ErrorKind(11)
    """`other error`."""

    def __init__(out self, value: Int):
        self._value = value

    @staticmethod
    def from_errno(errno: Int) -> ErrorKind:
        """The kind of an operating-system error number of a failed connect or socket call, as this platform numbers it (Linux:
        111 refused, 104 reset, 110 timed out, 103 aborted, 107 not connected; a Mac: 61, 54, 60, 53, 57; 32 broken pipe on
        both), any other number is `OTHER`."""
        if errno == _by_platform(111, 61):
            return ErrorKind.CONNECTION_REFUSED
        if errno == _by_platform(104, 54):
            return ErrorKind.CONNECTION_RESET
        if errno == _by_platform(110, 60):
            return ErrorKind.TIMED_OUT
        if errno == 32:
            return ErrorKind.BROKEN_PIPE
        if errno == _by_platform(103, 53):
            return ErrorKind.CONNECTION_ABORTED
        if errno == _by_platform(107, 57):
            return ErrorKind.NOT_CONNECTED
        return ErrorKind.OTHER

    @staticmethod
    def of_io(error: IoError) -> ErrorKind:
        """The kind of a file-layer error: not found, permission denied and invalid data keep theirs, every other is `OTHER`."""
        if error.kind == IoError.NOT_FOUND:
            return ErrorKind.NOT_FOUND
        if error.kind == IoError.PERMISSION_DENIED:
            return ErrorKind.PERMISSION_DENIED
        if error.kind == IoError.INVALID_DATA:
            return ErrorKind.INVALID_DATA
        return ErrorKind.OTHER

    def as_str(self) -> StaticString:
        """The words Rust's `Display` of the kind writes."""
        if self._value == 0:
            return "entity not found"
        if self._value == 1:
            return "permission denied"
        if self._value == 2:
            return "connection refused"
        if self._value == 3:
            return "connection reset"
        if self._value == 4:
            return "connection aborted"
        if self._value == 5:
            return "not connected"
        if self._value == 6:
            return "broken pipe"
        if self._value == 7:
            return "timed out"
        if self._value == 8:
            return "unexpected end of file"
        if self._value == 9:
            return "invalid data"
        if self._value == 10:
            return "unsupported"
        return "other error"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


def _errno_in(text: String) -> Optional[Int]:
    """The number after the first `errno=` of `text` that is not the tail of `s2n_errno=`; none when there is none."""
    var bytes = text.as_bytes()
    var marker = "errno=".as_bytes()
    var n = len(bytes)
    var i = 0
    while i + len(marker) <= n:
        var same = True
        for k in range(len(marker)):
            if bytes[i + k] != marker[k]:
                same = False
                break
        if same and not (i > 0 and bytes[i - 1] == UInt8(ord("_"))):
            var j = i + len(marker)
            var value = 0
            var digits = 0
            while j < n and bytes[j] >= UInt8(ord("0")) and bytes[j] <= UInt8(ord("9")):
                value = value * 10 + (Int(bytes[j]) - ord("0"))
                digits += 1
                j += 1
            if digits > 0:
                return Optional[Int](value)
        i += 1
    return None


def kind_of_failure(text: String) -> ErrorKind:
    """The kind of a failure komira raised as `text`: an `errno=N` of a failed connect is that error number's kind; a
    timeout (`timed out`, `HttpError[TIMEOUT]`, `CONNECT_TIMEOUT`) is `TIMED_OUT`; an end of the stream in the middle of a
    response (`EOF_MID_RESPONSE`) is `UNEXPECTED_EOF`; any other text is `OTHER`. The `s2n_errno=N` of a TLS failure is not a
    system error number and is not read as one."""
    var errno = _errno_in(text)
    if errno:
        return ErrorKind.from_errno(errno.value())
    if "timed out" in text or "HttpError[TIMEOUT]" in text or "CONNECT_TIMEOUT" in text:
        return ErrorKind.TIMED_OUT
    if "EOF_MID_RESPONSE" in text:
        return ErrorKind.UNEXPECTED_EOF
    return ErrorKind.OTHER


def is_certificate_refusal(text: String) -> Bool:
    """Whether `text` is a TLS handshake failure that names a certificate: it says `handshake failed` and its message holds
    `ertificate` (`certificate`, `Certificate`) or `ntrusted`. komira's TLS client gives no typed verify failure, so this is
    the rule the link reads a refusal of the peer's certificate by."""
    if "handshake failed" not in text:
        return False
    return "ertificate" in text or "ntrusted" in text
