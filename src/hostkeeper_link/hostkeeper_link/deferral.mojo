# =============================================================================
# deferral.mojo -- the deferral: an update the host declined for a reason about
# its moment, and the unix second before which the loop does not run that
# target again (design 5.2 step 6, 8.3).
# =============================================================================
#
# The port of the first half of crates/hostkeeper-link/src/deferral.rs (the
# `Book` of the second half is `book`).
#
# On disk. One file per service, `DEFERRAL_FILE` in the service's step-record
# directory (`<state-dir>/<service>/`), beside the step records. A write makes
# that directory, mode 0700, when it is not there; the state directory itself is
# never made. The time is in unix seconds, because a restart has no memory of
# the monotonic clock. The schema is the one kbf's agent gives its own deferral
# file, `{"target", "reason", "retry_after_unix"}` and nothing else, so either
# program reads a file of the other's; a key added later is ignored by both.
#
# Every access goes through a handle on the service's directory, opened without
# following a link and refused unless it is a directory owned by the daemon's
# user and closed to writes by group and others; the file is opened under that
# handle, again without following a link and without waiting on a special file,
# and only a regular file is read. A write goes to a new temporary file of mode
# 0600, synced, renamed over the file, and the directory synced; a removal syncs
# the directory too, so neither comes back after a crash.
#
# Deviations from the Rust: there is no `serde_json`; the file is read with the
# field readers of `hostkeeper_steps._json` (a derive's messages, komira's
# parse message for a text that is not JSON), and a file whose bytes are not
# UTF-8 is a `Json` error. The file calls are komira's `libc` (`openat`,
# `mkdirat`, `unlinkat`, `renameat`, `fstat`) and the write and sync helpers of
# `hostkeeper_steps._sys` (`_write_all`, `_fsync`), the one owner of the
# `fsync` call in this link unit; this module declares no external call.
# =============================================================================

from libc.at_calls import MkdirAnswer, OpenFlags, at_cwd, mkdirat, openat, renameat, unlinkat
from libc.file_calls import fchmod, fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind
from libc.sys_error import Errno, SysError

from hostkeeper_config import ServiceName, Version
from hostkeeper_steps._json import JsonShape, expect_object, parse, req_string, req_u64
from hostkeeper_steps._sys import IoError, _fsync, _write_all, geteuid, join, read_some
from hostkeeper_steps._text import is_utf8

from hostkeeper_link.names import Reason, WordError
from hostkeeper_link.order import DeferredReport

comptime DEFERRAL_FILE = "deferral.json"
"""The file's name in the service's step-record directory."""
comptime TEMP_FILE = ".deferral.json.tmp"
"""The temporary file a write goes through."""
comptime MAX_RETRY_SECS: UInt64 = 3600
"""The longest a deferral lasts, in seconds, whatever the verdict or an older file says: kbf's cap, and the coordinator's
backoff cap, so a bad retry hint cannot hold a host for long."""
comptime FILE_MAX: Int = 4096
"""The most bytes of the file that are read."""
comptime _U64_MAX: UInt64 = 0xFFFFFFFFFFFFFFFF


def saturating_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, or the greatest `u64` when the sum does not fit: `u64::saturating_add`."""
    if a > _U64_MAX - b:
        return _U64_MAX
    return a + b


def saturating_sub(a: UInt64, b: UInt64) -> UInt64:
    """`a - b`, or 0 when `b` is the greater: `u64::saturating_sub`."""
    if b > a:
        return 0
    return a - b


def _min(a: UInt64, b: UInt64) -> UInt64:
    if a < b:
        return a
    return b


struct Deferral(Copyable, Equatable, Movable):
    """A target the host declined, and until when."""

    var target: Version
    """The version declined."""
    var reason: Reason
    """Why."""
    var retry_after_unix: UInt64
    """The unix second from which the target may run again."""

    def __init__(out self, var target: Version, var reason: Reason, retry_after_unix: UInt64):
        self.target = target^
        self.reason = reason^
        self.retry_after_unix = retry_after_unix

    @staticmethod
    def starting(var target: Version, var reason: Reason, now: UInt64, retry_after_secs: UInt64) -> Self:
        """The deferral of a verdict at `now`: `retry_after_secs` from now, at most `MAX_RETRY_SECS`."""
        return Self(target^, reason^, saturating_add(now, _min(retry_after_secs, MAX_RETRY_SECS)))

    def read_at(self, now: UInt64) -> Self:
        """The deferral as read at `now`: its retry time no further than `MAX_RETRY_SECS` ahead."""
        return Self(
            self.target.copy(),
            self.reason.copy(),
            _min(self.retry_after_unix, saturating_add(now, MAX_RETRY_SECS)),
        )

    def report(self, now: UInt64) -> Optional[DeferredReport]:
        """The report a heartbeat at `now` carries: none once the retry time has come."""
        if now < self.retry_after_unix:
            return Optional[DeferredReport](
                DeferredReport(
                    target=self.target.copy(),
                    reason=self.reason.copy(),
                    retry_after_secs=self.retry_after_unix - now,
                )
            )
        return Optional[DeferredReport]()

    def declines(self, target: Version, now: UInt64) -> Bool:
        """Whether an update to `target` at `now` is one this deferral declines."""
        return self.target == target and now < self.retry_after_unix

    def to_bytes(self) -> List[UInt8]:
        """The file's text: `{"target":..,"reason":..,"retry_after_unix":N}`, compact, with no line feed. Both words are
        in grammars that need no escape."""
        var text = String('{"target":"') + self.target.as_str() + '","reason":"' + self.reason.as_str()
        text += '","retry_after_unix":' + String(self.retry_after_unix) + "}"
        return List[UInt8](text.as_bytes())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.target == other.target
            and self.reason == other.reason
            and self.retry_after_unix == other.retry_after_unix
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct DeferralError(Copyable, Equatable, Movable, Writable):
    """Why a deferral file is not used."""

    comptime IO: Int = 0
    """`cannot read {path}: {source}`."""
    comptime NOT_REGULAR: Int = 1
    """`{path} is not a regular file`."""
    comptime TOO_LONG: Int = 2
    """`{path} is longer than 4096 bytes`."""
    comptime JSON: Int = 3
    """`{path} is not a deferral: {source}`."""
    comptime GRAMMAR: Int = 4
    """`{path} holds a target or a reason outside its grammar`."""
    var kind: Int
    """Which of the five."""
    var path: String
    """The file."""
    var source: String
    """The text of the underlying error (`IO` and `JSON`)."""

    def __init__(out self, kind: Int, path: String, source: String):
        self.kind = kind
        self.path = path.copy()
        self.source = source.copy()

    @staticmethod
    def io(path: String, source: IoError) -> Self:
        return Self(Self.IO, path, String(source))

    @staticmethod
    def not_regular(path: String) -> Self:
        return Self(Self.NOT_REGULAR, path, String())

    @staticmethod
    def too_long(path: String) -> Self:
        return Self(Self.TOO_LONG, path, String())

    @staticmethod
    def json(path: String, source: String) -> Self:
        return Self(Self.JSON, path, source)

    @staticmethod
    def grammar(path: String) -> Self:
        return Self(Self.GRAMMAR, path, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.path == other.path and self.source == other.source

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write("cannot read ", self.path, ": ", self.source)
        elif self.kind == Self.NOT_REGULAR:
            writer.write(self.path, " is not a regular file")
        elif self.kind == Self.TOO_LONG:
            writer.write(self.path, " is longer than ", FILE_MAX, " bytes")
        elif self.kind == Self.JSON:
            writer.write(self.path, " is not a deferral: ", self.source)
        else:
            writer.write(self.path, " holds a target or a reason outside its grammar")


def _os(e: SysError) -> IoError:
    """The `IoError` of a failed libc call."""
    return IoError.os(Int(e.code))


def _open_at(dir: Int32, name: String, flags: OpenFlags, mode: Int = 0o600) raises IoError -> OwnedFd:
    """`openat` of `name` under the directory `dir`, its failure as an `IoError`."""
    try:
        return openat(dir, name, flags, mode)
    except e:
        raise _os(e)


def _remove(dir: OwnedFd, name: String) raises IoError:
    """Removes `name` from `dir`; a name that is not there is fine."""
    try:
        unlinkat(dir.raw(), name, False)
    except e:
        if e.errno == Errno.ENOENT:
            return
        raise _os(e)


struct Deferrals(Copyable, Movable):
    """The deferral files under a state directory."""

    var dir: String
    """The directory of the services' step-record directories."""

    def __init__(out self, state_dir: String):
        self.dir = state_dir.copy()

    def path(self, service: ServiceName) -> String:
        """The file of `service`."""
        return join(join(self.dir, service.as_str()), DEFERRAL_FILE)

    def _directory(self, service: ServiceName) raises IoError -> OwnedFd:
        """A handle on the step-record directory of `service`: not a link, a directory, owned by this process's user and not
        writable by group or others."""
        var path = join(self.dir, service.as_str())
        var dir = _open_at(at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY | OpenFlags.NO_FOLLOW)
        var uid: UInt32
        var mode: Int
        try:
            var meta = fstat(dir.raw())
            uid = meta.uid
            mode = meta.mode
        except e:
            raise _os(e)
        if uid == geteuid() and (mode & 0o022) == 0:
            return dir^
        raise IoError.own(IoError.PERMISSION_DENIED, path + " is not a directory of this user alone")

    def _open(self, service: ServiceName) raises IoError -> OwnedFd:
        """The file of `service`, opened under a handle on its directory: not through a link, and without waiting on a special
        file."""
        var dir = self._directory(service)
        var file = _open_at(dir.raw(), DEFERRAL_FILE, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK)
        # The directory's handle is closed only here, after the open that is made under it.
        _ = dir^
        return file^

    def load(self, service: ServiceName) raises DeferralError -> Optional[Deferral]:
        """The deferral of `service` as the file holds it; none when there is no file or no step-record directory.

        Raises when the directory or the file is there and cannot be used: a link, a directory not the daemon's alone, not a
        regular file, longer than `FILE_MAX`, or no deferral.
        """
        var path = self.path(service)
        var file: OwnedFd
        try:
            file = self._open(service)
        except e:
            if e.kind == IoError.NOT_FOUND:
                return Optional[Deferral]()
            raise DeferralError.io(path, e)
        var regular: Bool
        try:
            var meta = fstat(file.raw())
            regular = meta.kind == FileKind.REGULAR
        except e:
            raise DeferralError.io(path, _os(e))
        if not regular:
            raise DeferralError.not_regular(path)
        var bytes = List[UInt8]()
        var chunk = List[UInt8]()
        try:
            while len(bytes) < FILE_MAX + 1:
                var n = read_some(file, chunk, FILE_MAX + 1 - len(bytes))
                if n == 0:
                    break
                bytes.extend(Span(chunk)[0:n])
        except e:
            raise DeferralError.io(path, e)
        if len(bytes) > FILE_MAX:
            raise DeferralError.too_long(path)
        if not is_utf8(Span(bytes)):
            raise DeferralError.json(path, "invalid unicode code point")
        var target_text: String
        var reason_text: String
        var retry: UInt64
        try:
            var value = parse(String(unsafe_from_utf8=Span(bytes)))
            expect_object(value, "struct OnDisk")
            target_text = req_string(value, "target")
            reason_text = req_string(value, "reason")
            retry = req_u64(value, "retry_after_unix")
        except shape:
            raise DeferralError.json(path, String(shape))
        var target: Version
        var reason: Reason
        try:
            target = Version.parse(target_text)
        except:
            raise DeferralError.grammar(path)
        try:
            reason = Reason.new(reason_text)
        except:
            raise DeferralError.grammar(path)
        return Optional[Deferral](Deferral(target^, reason^, retry))

    def save(self, service: ServiceName, deferral: Deferral) raises IoError:
        """Records `deferral` for `service`, durably. The service's directory is made, mode 0700, when it is not there. A
        temporary file left by a crash is removed first, never written through.

        Raises when the service's directory cannot be made or used, or does not take the file; the file it had is left as it
        was.
        """
        var path = join(self.dir, service.as_str())
        var made = False
        try:
            made = mkdirat(at_cwd(), path, 0o700) == MkdirAnswer.MADE
        except e:
            raise _os(e)
        var dir = self._directory(service)
        if made:
            # 0700 whatever the umask took from it, as the executor sets its directories.
            try:
                fchmod(dir.raw(), 0o700)
            except e:
                raise _os(e)
        _remove(dir, TEMP_FILE)
        var body = deferral.to_bytes()
        var file = _open_at(
            dir.raw(),
            TEMP_FILE,
            OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE | OpenFlags.NO_FOLLOW,
            0o600,
        )
        _write_all(file, Span(body), join(path, TEMP_FILE))
        _fsync(file)
        _ = file^
        try:
            renameat(dir.raw(), TEMP_FILE, dir.raw(), DEFERRAL_FILE)
        except e:
            raise _os(e)
        _fsync(dir)

    def clear(self, service: ServiceName) raises IoError:
        """Forgets the deferral of `service`, durably; none, or no step-record directory, is not an error."""
        var dir: OwnedFd
        try:
            dir = self._directory(service)
        except e:
            if e.kind == IoError.NOT_FOUND:
                return
            raise e^
        _remove(dir, DEFERRAL_FILE)
        _fsync(dir)
