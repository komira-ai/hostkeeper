# =============================================================================
# halt.mojo -- the held halt generation of each service.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/halt.rs (docs/design/hostkeeper-design.md, sections 6.2 and 10).
#
# The halt generation a halt of the service is held under, persisted beside its step record so that a restart cannot lift a halt.
# A generation strictly above it lifts the halt.
#
# The file is `<state-dir>/<service>/held-halt`: a decimal number and a newline, mode 0600, written with a temporary file, fsync,
# rename and a directory fsync. It exists only while the service's step record holds a halt (`Finished{Halt}`): the first reply
# that names the service's generation after the halt writes the generation the reply before it named, and every lift removes it,
# the record cleared first. A service with no halt has none, whatever generation the coordinator sends; one left with no halt is
# removed at the next reply that names the service. A missing file is 0. A file that does not hold a number is an error, never
# read as 0, and the executor runs no order of that service until it reads. While the file exists its generation is only ever
# raised (`HaltStore.raise_to`).
#
# Deviations from the Rust:
#   * `raise` is `raise_to` (a Mojo keyword).
#   * `HaltError` is one struct with a `kind` and the fields of every kind (the fields of the kinds a value is not hold their
#     defaults), with a constructor per variant; its `io` source is the field `source` (a field cannot be named as the
#     constructor `io` is).
#   * The test's `HaltGate` closure is a `WriteGate` (data) of `files`.
#   * `written_unix` follows a link to the file, as `fs::metadata` does, through `real_path`.
#   * `Result` is a typed raise: the methods raise the `HaltError` where Rust returns `Err`.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.names import ServiceName

from hostkeeper_steps._sys import IoError, fsync_dir, join, lstat, real_path, read_text, unlink

from hostkeeper_daemon.files import WriteGate, make_private, write_atomic


comptime HELD_HALT_FILE = "held-halt"
"""The file's name in the service's state directory."""

comptime _MAX_U64_DIV_10: UInt64 = 1844674407370955161
"""`u64::MAX / 10`: past it, one more digit overflows."""


struct HaltError(Copyable, Movable, Writable):
    """Why a held halt generation could not be read or raised."""

    comptime IO: Int = 0
    """The file could not be read or written (`source`)."""
    comptime GARBAGE: Int = 1
    """The file does not hold a number (`text`)."""
    comptime LOWER: Int = 2
    """A lower generation was asked than the one held (`held`, `asked`)."""

    var kind: Int
    var service: String
    var source: IoError
    """`IO` only."""
    var text: String
    """`GARBAGE` only: what the file held."""
    var held: UInt64
    """`LOWER` only."""
    var asked: UInt64
    """`LOWER` only."""

    def __init__(out self, kind: Int, service: String):
        self.kind = kind
        self.service = service.copy()
        self.source = IoError.other("")
        self.text = String()
        self.held = 0
        self.asked = 0

    @staticmethod
    def io(service: String, source: IoError) -> Self:
        """`HaltError::Io`."""
        var error = HaltError(HaltError.IO, service)
        error.source = source.copy()
        return error^

    @staticmethod
    def garbage(service: String, text: String) -> Self:
        """`HaltError::Garbage`."""
        var error = HaltError(HaltError.GARBAGE, service)
        error.text = text.copy()
        return error^

    @staticmethod
    def lower(service: String, held: UInt64, asked: UInt64) -> Self:
        """`HaltError::Lower`."""
        var error = HaltError(HaltError.LOWER, service)
        error.held = held
        error.asked = asked
        return error^

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write(
                "the held halt generation of ", self.service, " cannot be read or written: ", self.source
            )
        elif self.kind == Self.GARBAGE:
            writer.write(
                "the held halt generation of ", self.service, " is not a number: ", debug_str(self.text)
            )
        else:
            writer.write(
                "the held halt generation of ",
                self.service,
                " is ",
                self.held,
                "; it is never lowered to ",
                self.asked,
            )


def _number(text: String) -> Optional[UInt64]:
    """What the file's text holds: digits and one newline, nothing else; none for any other text and for a number past 64 bits."""
    var bytes = text.as_bytes()
    var count = len(bytes)
    if count < 2 or bytes[count - 1] != UInt8(ord("\n")):
        return None
    var value = UInt64(0)
    for i in range(count - 1):
        var byte = bytes[i]
        if byte < UInt8(ord("0")) or byte > UInt8(ord("9")):
            return None
        var digit = UInt64(Int(byte) - ord("0"))
        if value > _MAX_U64_DIV_10 or (value == _MAX_U64_DIV_10 and digit > 5):
            return None
        value = value * 10 + digit
    return Optional[UInt64](value)


def _read_if_there(path: String) raises IoError -> Optional[String]:
    """The text of the file `path`; none when there is no such file."""
    try:
        return Optional[String](read_text(path))
    except e:
        if e.kind == IoError.NOT_FOUND:
            return None
        raise e^


struct HaltStore(Copyable, Movable):
    """The held halt generations, one file per service under the state directory."""

    var _state_dir: String
    var _gate: WriteGate

    def __init__(out self, state_dir: String):
        self._state_dir = state_dir.copy()
        self._gate = WriteGate.never()

    def with_gate(var self, gate: WriteGate) -> Self:
        """The same store, its writes stopped wherever `gate` says."""
        self._gate = gate.copy()
        return self^

    def _dir(self, service: ServiceName) -> String:
        return join(self._state_dir, service.as_str())

    def get(self, service: ServiceName) raises HaltError -> UInt64:
        """The generation `service` is held under; 0 when it has none."""
        var held = self.read(service)
        if held:
            return held.value()
        return 0

    def read(self, service: ServiceName) raises HaltError -> Optional[UInt64]:
        """The generation written for `service`; none when no file is written."""
        var found = Optional[String]()
        var failed = Optional[IoError]()
        try:
            found = _read_if_there(join(self._dir(service), HELD_HALT_FILE))
        except e:
            failed = Optional[IoError](e.copy())
        if failed:
            raise HaltError.io(service.as_str(), failed.value())
        if not found:
            return None
        var number = _number(found.value())
        if not number:
            raise HaltError.garbage(service.as_str(), found.value())
        return number

    def written_unix(self, service: ServiceName) -> Optional[UInt64]:
        """When the generation of `service` was last written, in unix seconds (the file's modification time, which `raise_to`
        sets); none when none is written, or the time cannot be read or is before 1970."""
        try:
            var found = lstat(real_path(join(self._dir(service), HELD_HALT_FILE)))
            if not found or found.value().mtime_ns < 0:
                return None
            return Optional[UInt64](UInt64(found.value().mtime_ns // 1_000_000_000))
        except e:
            return None

    def raise_to(self, service: ServiceName, generation: UInt64) raises HaltError:
        """Raises the generation of `service` to `generation`, durably; the same generation again changes nothing, and a lower
        one is refused (`HaltError.LOWER`) and changes nothing."""
        var held = self.get(service)
        if generation < held:
            raise HaltError.lower(service.as_str(), held, generation)
        if generation == held:
            return
        self.hold(service, generation)

    def hold(self, service: ServiceName, generation: UInt64) raises HaltError:
        """Writes `generation` as the one `service` is held under, durably, whatever the file held: a halt with no file written
        is held under it from now on."""
        var dir = self._dir(service)
        var text = String(generation) + "\n"
        var failed = Optional[IoError]()
        try:
            make_private(dir)
            write_atomic(dir, HELD_HALT_FILE, text.as_bytes(), self._gate)
        except e:
            failed = Optional[IoError](e.copy())
        if failed:
            raise HaltError.io(service.as_str(), failed.value())

    def remove(self, service: ServiceName) raises HaltError:
        """Removes the file of `service`, durably (the directory is synced): its halt is lifted, or it holds none. No file is no
        error."""
        var dir = self._dir(service)
        var removed = True
        var failed = Optional[IoError]()
        try:
            unlink(join(dir, HELD_HALT_FILE))
        except e:
            if e.kind == IoError.NOT_FOUND:
                removed = False
            else:
                failed = Optional[IoError](e.copy())
        if failed:
            raise HaltError.io(service.as_str(), failed.value())
        if not removed:
            return
        try:
            fsync_dir(dir)
        except e:
            failed = Optional[IoError](e.copy())
        if failed:
            raise HaltError.io(service.as_str(), failed.value())
