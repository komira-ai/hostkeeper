# =============================================================================
# pin.mojo -- the pin of a service: the one version of it the host keeps whatever its age.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/pin.rs, lines 1 to 175 and `is_operator_force` (docs/design/hostkeeper-design.md, Q14
# and Q16); `gate` and `cleared` need the context and are in `pin_gate`.
#
# The file `pins/<service>` beside the state directory, `/var/lib/updater/pins/<service>` with the default `--state-dir`, names
# the one version of the service the host keeps whatever its age, and holds the coordinator's orders for the service while it
# stands. It holds the version and nothing else, with one newline after it or none. Root writes it with `hostkeeper pin` or
# `hostkeeper activate --pin`, and removes it with `hostkeeper unpin`; the daemon removes it in one case only, an operator's
# `force` that names the version it pins, once that force has run: a `force` whose order id is `force-<generation>`, as the
# coordinator makes it for `hk releases force`. Every reader `look`s at it the same way:
#
#   * no file: no pin;
#   * a link, anything but a regular file, a file owned by an account other than root (or the account the reader runs as), or a
#     file its group or others may write: not a pin, since someone other than root may have put it there. The service is not
#     held, and the daemon says so in the alert `ALERT_NOT_A_PIN`;
#   * root's regular file that holds a version: the pin;
#   * root's regular file that cannot be read or holds anything else, or a name that cannot be looked at: unreadable. It may
#     name a version to keep, so the service is held (the deferral `pin_unreadable`) and the prune deletes nothing.
#
# Deviations from the Rust:
#   * `Look` is one struct with a `kind`, a `version` (`PINNED`) and a `text` (`NOT_A_PIN`, `UNREADABLE`); one constructor per
#     variant. It writes as Rust's `Debug` does.
#   * Paths are `String`s; `path` takes the last component of `state_dir` off as `Path::with_file_name` does (a trailing `/` is
#     ignored; a state directory with no parent gives `pins` or `/pins`).
#   * A file with a byte past 0x7F is read as Rust reads a file that is not UTF-8 (as empty text): both that and a valid text
#     with such a byte hold no version, so the answer is the same and no string is made of ill-formed bytes.
#   * A `Result` of `io::Result` is a typed raise of the `IoError` (`write`, `remove`).
# =============================================================================

from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.names import ServiceName, Version

from hostkeeper_steps._sys import (
    IoError,
    fstat_fd,
    fsync_dir,
    geteuid,
    join,
    lstat,
    open_nofollow,
    read_some,
    unlink,
)

from hostkeeper_daemon.files import WriteGate, make_private, write_atomic


comptime PINS_DIR = "pins"
"""The directory of the pins, beside the state directory."""

comptime ALERT_NOT_A_PIN = "not_a_pin"
"""The alert of a file at a pin's path that is not a pin."""

comptime ALERT_PIN_NOT_CLEARED = "pin_not_cleared"
"""The alert of a pin a coordinator `force` to its version ran past and could not remove."""

comptime PINNED_RETRY_SECS: UInt64 = 60
"""The seconds an order held by a pin is deferred for: the coordinator asks again after its own backoff, which is at least this."""

comptime MAX_PIN_BYTES: Int = 1024
"""The most bytes of a pin that are read: more than the longest version and its newline."""


struct Look(Copyable, Equatable, Movable, Writable):
    """What is at the path of a service's pin."""

    comptime ABSENT: Int = 0
    """No file: the service follows the coordinator."""
    comptime PINNED: Int = 1
    """Root's pin, naming `version`."""
    comptime NOT_A_PIN: Int = 2
    """A file that is not a pin, for the reason `text`: the service follows the coordinator."""
    comptime UNREADABLE: Int = 3
    """Root's file, or a name that cannot be looked at, whose version cannot be read, for the reason `text`: the service is held."""

    var kind: Int
    var version: Optional[Version]
    """`PINNED` only."""
    var text: String
    """`NOT_A_PIN` and `UNREADABLE`: the reason."""

    def __init__(out self, kind: Int, var version: Optional[Version], var text: String):
        self.kind = kind
        self.version = version^
        self.text = text^

    @staticmethod
    def absent() -> Self:
        """`Look::Absent`."""
        return Look(Look.ABSENT, None, String())

    @staticmethod
    def pinned(version: Version) -> Self:
        """`Look::Pinned(version)`."""
        return Look(Look.PINNED, Optional[Version](version.copy()), String())

    @staticmethod
    def not_a_pin(text: String) -> Self:
        """`Look::NotAPin(text)`."""
        return Look(Look.NOT_A_PIN, None, text.copy())

    @staticmethod
    def unreadable(text: String) -> Self:
        """`Look::Unreadable(text)`."""
        return Look(Look.UNREADABLE, None, text.copy())

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or self.text != other.text:
            return False
        if self.version is not None and other.version is not None:
            return self.version.value() == other.version.value()
        return self.version is None and other.version is None

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self.kind == Self.ABSENT:
            writer.write("Absent")
        elif self.kind == Self.PINNED:
            writer.write("Pinned(", debug_str(self.version.value().as_str()), ")")
        elif self.kind == Self.NOT_A_PIN:
            writer.write("NotAPin(", debug_str(self.text), ")")
        else:
            writer.write("Unreadable(", debug_str(self.text), ")")


def _pins_dir(state_dir: String) -> String:
    """The directory of the pins for the state directory `state_dir`: `pins` beside it (`state_dir.with_file_name("pins")`)."""
    var bytes = state_dir.as_bytes()
    var end = len(bytes)
    while end > 1 and bytes[end - 1] == UInt8(ord("/")):
        end -= 1
    if end == 1 and bytes[0] == UInt8(ord("/")):
        return "/" + PINS_DIR
    var slash = -1
    for i in range(end):
        if bytes[i] == UInt8(ord("/")):
            slash = i
    if slash < 0:
        return String(PINS_DIR)
    if slash == 0:
        return "/" + PINS_DIR
    return String(unsafe_from_utf8=bytes[:slash]) + "/" + PINS_DIR


def path(state_dir: String, service: ServiceName) -> String:
    """The path of the pin of `service`, for the state directory `state_dir`: `pins/<service>` beside it."""
    return join(_pins_dir(state_dir), service.as_str())


def look(path: String) -> Look:
    """What is at `path`, a pin only when root, or the account this process runs as, owns it."""
    var trusted = List[UInt32]()
    trusted.append(0)
    trusted.append(geteuid())
    return look_as(path, trusted)


def look_as(path: String, trusted: List[UInt32]) -> Look:
    """What is at `path`, a pin only when one of the accounts `trusted` owns it."""
    try:
        return _looked(path, trusted)
    except found:
        return found^


def _untrusted(meta: FileStat, trusted: List[UInt32]) -> Optional[String]:
    """Why a file with `meta` is not a pin, or none when it may be one."""
    if meta.kind != FileKind.REGULAR:
        return Optional[String]("it is not a regular file (a link, a directory or a device)")
    var known = False
    for i in range(len(trusted)):
        if trusted[i] == meta.uid:
            known = True
    if not known:
        return Optional[String]("it is owned by the account " + String(meta.uid) + ", not root")
    if meta.mode & 0o022 != 0:
        return Optional[String]("its group or others may write it")
    return None


def _unreadable(path: String, error: IoError) -> Look:
    return Look.unreadable("the pin " + path + " cannot be read: " + String(error))


def _not_a_pin(path: String, why: String) -> Look:
    return Look.not_a_pin("the file " + path + " is not a pin: " + why)


def _open(path: String, trusted: List[UInt32]) raises Look -> Optional[OwnedFd]:
    """The pin's file open, none when there is none. A file that does not open is the error: a link, a socket, a file this
    account may not read, or a name that cannot be looked at. One that is not root's is no pin; any other may be root's pin."""
    # O_NOFOLLOW: a link is never followed; O_NONBLOCK: a pipe put there is never waited on.
    var failure = Optional[IoError]()
    try:
        return Optional[OwnedFd](open_nofollow(path, True))
    except e:
        failure = Optional[IoError](e.copy())
    var error = failure.take()
    if error.kind == IoError.NOT_FOUND:
        return None
    var why = Optional[String]()
    try:
        var meta = lstat(path)
        if meta:
            why = _untrusted(meta.value(), trusted)
    except e:
        why = None
    if why:
        raise _not_a_pin(path, why.value())
    raise _unreadable(path, error)


struct _Read(Movable):
    """What the open pin held: why it is not root's, or its bytes, or the error that stopped the read."""

    var why: Optional[String]
    var bytes: List[UInt8]
    var error: Optional[IoError]

    def __init__(out self):
        self.why = None
        self.bytes = List[UInt8]()
        self.error = None


def _read(fd: OwnedFd, trusted: List[UInt32]) -> _Read:
    """The facts of the open file, and (when it may be a pin) its first `MAX_PIN_BYTES` bytes."""
    var out = _Read()
    try:
        out.why = _untrusted(fstat_fd(fd), trusted)
        if out.why:
            return out^
        var chunk = List[UInt8]()
        while len(out.bytes) < MAX_PIN_BYTES:
            var n = read_some(fd, chunk, MAX_PIN_BYTES - len(out.bytes))
            if n <= 0:
                break
            out.bytes.extend(Span(chunk))
    except e:
        out.error = Optional[IoError](e.copy())
    return out^


def _looked(path: String, trusted: List[UInt32]) raises Look -> Look:
    """`look_as`, with every answer but a pin as the error."""
    var opened = _open(path, trusted)
    if not opened:
        return Look.absent()
    var got = _read(opened.value(), trusted)
    if got.error:
        raise _unreadable(path, got.error.value())
    if got.why:
        raise _not_a_pin(path, got.why.value())
    # Text that is not UTF-8 counts as empty, as in the Rust.
    var text = String()
    var plain = True
    for i in range(len(got.bytes)):
        if got.bytes[i] >= 0x80:
            plain = False
    if plain:
        var count = len(got.bytes)
        if count > 0 and got.bytes[count - 1] == UInt8(ord("\n")):
            count -= 1
        text = String(unsafe_from_utf8=Span(got.bytes)[:count])
    try:
        return Look.pinned(Version.parse(text))
    except e:
        raise Look.unreadable("the pin " + path + " does not hold a version")


def write(state_dir: String, service: ServiceName, version: Version) raises IoError:
    """Pins `service` at `version` for the state directory `state_dir`: the file written whole, mode 0600, in the pins directory
    made mode 0700, both fsynced."""
    var dir = _pins_dir(state_dir)
    make_private(dir)
    var text = version.as_str() + "\n"
    write_atomic(dir, service.as_str(), text.as_bytes(), WriteGate.never())


def remove(state_dir: String, service: ServiceName) raises IoError -> Bool:
    """Removes whatever is at the pin's path of `service`, a link or a file that is not a pin included, and fsyncs the pins
    directory: `True` when something was there."""
    try:
        unlink(path(state_dir, service))
    except e:
        if e.kind == IoError.NOT_FOUND:
            return False
        raise e^
    fsync_dir(_pins_dir(state_dir))
    return True


def is_operator_force(order_id: Optional[String]) -> Bool:
    """Whether `order_id` is an operator's force id, `force-<generation>`: `force-` and then digits alone, as
    `ForceRecord::order_id` of the coordinator makes it."""
    if not order_id:
        return False
    var id = order_id.value().as_bytes()
    var prefix = "force-".as_bytes()
    if len(id) <= len(prefix):
        return False
    for i in range(len(prefix)):
        if id[i] != prefix[i]:
            return False
    for i in range(len(prefix), len(id)):
        if id[i] < UInt8(ord("0")) or id[i] > UInt8(ord("9")):
            return False
    return True
