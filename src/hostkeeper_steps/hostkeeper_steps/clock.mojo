# =============================================================================
# clock.mojo -- time as an input: the monotonic clock with a boot id, and the
# stamp taken from it.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/clock.rs. The runner and the dead-man
# read the clock through `StepClock`, so a test drives them with a clock that
# moves only when told to (`FakeClock` of `fakes`). The boot id the clock is read
# under comes from a `BootIdSource`, the port of the host's kernel: `ProcBootId`
# on Linux. A boot id is never empty: when it cannot be read the clock says so
# (`BootIdError`), and a stamp taken then is of an unknown boot, which is never
# the same boot as any other.
#
# Deviations from the Rust: `Clock` is `StepClock`, so that it does not take the
# name of komira's `clock.Clock`; the clocks and the boot id sources are
# handles (copies share what they hold) where Rust shares an `Arc`; a port is a
# trait parameter (`SystemClock[B: BootIdSource]`) where Rust boxes a trait
# object; a stamp is written to and read from JSON through `to_json` and
# `from_json` (the Rust derives them; the layout is the same, and the message of
# an error is serde's, but for komira's own parse message); the `Ord` and `Hash`
# of `BootId` are not ported (nothing uses them); `SystemClock.sleep_secs` is
# the usleep(3) of `_sys`, a half second at a time.
# =============================================================================

from clock import now_ns

from hostkeeper_config import debug_str

from hostkeeper_steps._json import (
    JsonShape,
    expect_object,
    parse,
    req_string,
    req_u64,
)
from hostkeeper_steps._sys import IoError, read_text, sleep_secs as _sleep_secs
from hostkeeper_steps._text import is_ascii_hexdigit, trim

from json import JsonValue

comptime PROC_BOOT_ID = "/proc/sys/kernel/random/boot_id"
"""The file of Linux's boot id."""

comptime _PROC_SOURCE = "the kernel's boot_id file"
"""What a boot id read from the file of Linux's is said to be read from."""


struct BootIdError(Copyable, Equatable, Movable, Writable):
    """Why the boot id cannot be had. The caller decides what an unknown boot means; a stamp of one is never of the same
    boot as another (`Stamp.same_boot`)."""

    comptime READ: Int = 0
    """The source could not be read."""
    comptime EMPTY: Int = 1
    """The source holds nothing but white space."""
    comptime NOT_UUID: Int = 2
    """The source holds something that is not a UUID."""
    var kind: Int
    """Which refusal this is: `READ`, `EMPTY` or `NOT_UUID`."""
    var source: String
    """Where the id was read from (the Rust `from`)."""
    var text: String
    """What was read, for `NOT_UUID`."""
    var io: IoError
    """Why the read failed, for `READ`."""

    def __init__(out self, kind: Int, source: String, text: String, io: IoError):
        self.kind = kind
        self.source = source.copy()
        self.text = text.copy()
        self.io = io.copy()

    @staticmethod
    def read(source: String, io: IoError) -> Self:
        """The source `source` could not be read, for the reason `io`."""
        return Self(Self.READ, source, String(), io)

    @staticmethod
    def empty(source: String) -> Self:
        """The source `source` holds nothing but white space."""
        return Self(Self.EMPTY, source, String(), IoError.other(String()))

    @staticmethod
    def not_uuid(source: String, text: String) -> Self:
        """The source `source` holds `text`, which is not a UUID."""
        return Self(Self.NOT_UUID, source, text, IoError.other(String()))

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.READ:
            writer.write("the boot id cannot be read from ", self.source, ": ", self.io)
        elif self.kind == Self.EMPTY:
            writer.write("the boot id read from ", self.source, " is empty")
        else:
            writer.write("the boot id read from ", self.source, " is not a UUID: ", debug_str(self.text))


def _is_uuid(text: String) -> Bool:
    """Whether `text` is a UUID in its text form: five groups of 8, 4, 4, 4 and 12 hexadecimal digits joined by `-`."""
    var lengths: List[Int] = [8, 4, 4, 4, 12]
    var group = 0
    var length = 0
    for b in text.as_bytes():
        if b == UInt8(ord("-")):
            if group >= 4 or length != lengths[group]:
                return False
            group += 1
            length = 0
        elif is_ascii_hexdigit(b):
            length += 1
        else:
            return False
    return group == 4 and length == lengths[4]


struct BootId(Copyable, Equatable, Movable, Writable):
    """The id of one boot of the host: not empty, without surrounding white space."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked.copy()

    @staticmethod
    def new(source: String, text: String) raises BootIdError -> BootId:
        """`text` trimmed, read from `source`: refused when nothing is left."""
        var id = trim(text)
        if id.byte_length() == 0:
            raise BootIdError.empty(source)
        return BootId(_checked=id)

    @staticmethod
    def uuid(source: String, text: String) raises BootIdError -> BootId:
        """`text` trimmed, read from `source`: refused when it is empty or not a UUID (`8-4-4-4-12` hexadecimal digits,
        either case), the form of the kernels' boot ids."""
        var id = BootId.new(source, text)
        if not _is_uuid(id._text):
            raise BootIdError.not_uuid(source, id._text)
        return id^

    def as_str(self) -> String:
        """The id as text."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


trait StepClock(Copyable, Deinitable, Movable):
    """A monotonic clock with a boot id. A clock is a handle: its copies read, and move, one time."""

    def mono_secs(self) -> UInt64:
        """Whole seconds on a monotonic clock. Comparable only under the same `boot_id`."""
        ...

    def boot_id(self) raises BootIdError -> BootId:
        """An id that changes when the host boots (the kernel's boot id), or why it cannot be read."""
        ...

    def sleep_secs(self, secs: UInt64):
        """Waits for `secs` seconds."""
        ...


trait BootIdSource(Copyable, Deinitable, Movable):
    """The port of the host's boot id: where `SystemClock` reads it."""

    def read(self) raises BootIdError -> BootId:
        """This boot's id, or why it cannot be read."""
        ...


struct ProcBootId(BootIdSource, Copyable, Movable):
    """The boot id of Linux: the UUID in a file, `PROC_BOOT_ID` on the host."""

    var _path: String

    def __init__(out self, path: String):
        self._path = path.copy()

    @staticmethod
    def host() -> Self:
        """The host's: `PROC_BOOT_ID`."""
        return Self(String(PROC_BOOT_ID))

    @staticmethod
    def at(path: String) -> Self:
        """The boot id in the file at `path`, for a test's fixture."""
        return Self(path)

    def path(self) -> String:
        """The file the boot id is read from."""
        return self._path.copy()

    def read(self) raises BootIdError -> BootId:
        var text: String
        try:
            text = read_text(self._path)
        except e:
            raise BootIdError.read(_PROC_SOURCE, e)
        return BootId.uuid(_PROC_SOURCE, text)


struct Stamp(Copyable, Equatable, Movable, Writable):
    """A point on the monotonic clock, with the boot it was read in: `None` when the boot id could not be read then. On
    disk an unknown boot is the empty `boot_id` older releases wrote on a Mac, so the format is unchanged and their stamps
    read as of an unknown boot."""

    var boot_id: Optional[BootId]
    """The boot the stamp was read in, none when it could not be read."""
    var mono_secs: UInt64
    """The monotonic seconds."""

    def __init__(out self, var boot_id: Optional[BootId], mono_secs: UInt64):
        self.boot_id = boot_id^
        self.mono_secs = mono_secs

    @staticmethod
    def now[C: StepClock](clock: C) -> Stamp:
        """Now, on `clock`; of an unknown boot when its boot id cannot be read."""
        var id = Optional[BootId]()
        try:
            id = Optional[BootId](clock.boot_id())
        except:
            pass
        return Stamp(id^, clock.mono_secs())

    def same_boot(self, other: Stamp) -> Bool:
        """Whether this stamp and `other` were read in the same boot: both boot ids are known and equal. A stamp of an unknown
        boot may be of any boot, so it is of the same boot as none."""
        if not self.boot_id or not other.boot_id:
            return False
        return self.boot_id.value() == other.boot_id.value()

    def elapsed_secs[C: StepClock](self, clock: C) -> Optional[UInt64]:
        """Seconds from this stamp to now, `None` when the host may have booted since: the boot ids differ, or either is
        unknown. The time that passed before a reboot is unknown; a caller that bounds a window by this stamp restarts the
        window."""
        var now = Stamp.now(clock)
        if not self.same_boot(now):
            return None
        if now.mono_secs < self.mono_secs:
            return Optional[UInt64](UInt64(0))
        return Optional[UInt64](now.mono_secs - self.mono_secs)

    def to_value(self) raises -> JsonValue:
        """The stamp as the JSON object it is on disk: `boot_id` (`""` for an unknown boot) and `mono_secs`."""
        var out = JsonValue.empty_object()
        var id = String()
        if self.boot_id:
            id = self.boot_id.value().as_str()
        out.set_member("boot_id", JsonValue.from_string(id^))
        out.set_member("mono_secs", JsonValue.from_u64(self.mono_secs))
        return out^

    def to_json(self) raises -> String:
        """The stamp as `serde_json::to_string` writes it: `{"boot_id":"<id or empty>","mono_secs":N}`."""
        return self.to_value().serialize()

    @staticmethod
    def from_value(value: JsonValue) raises JsonShape -> Stamp:
        """The stamp the JSON object `value` holds: a `boot_id` that is empty or blank is an unknown boot."""
        expect_object(value, "struct Stamp")
        var text = req_string(value, "boot_id")
        var id = Optional[BootId]()
        try:
            id = Optional[BootId](BootId.new("a stamp", text))
        except:
            pass
        return Stamp(id^, req_u64(value, "mono_secs"))

    @staticmethod
    def from_json(text: String) raises JsonShape -> Stamp:
        """The stamp the JSON text `text` holds."""
        return Stamp.from_value(parse(text))

    def __eq__(self, other: Self) -> Bool:
        if self.mono_secs != other.mono_secs:
            return False
        if Bool(self.boot_id) and Bool(other.boot_id):
            return self.boot_id.value() == other.boot_id.value()
        return not Bool(self.boot_id) and not Bool(other.boot_id)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Stamp { boot_id: Some("a"), mono_secs: 1 }`."""
        if self.boot_id:
            writer.write("Stamp { boot_id: Some(", debug_str(self.boot_id.value().as_str()), ")")
        else:
            writer.write("Stamp { boot_id: None")
        writer.write(", mono_secs: ", self.mono_secs, " }")


struct SystemClock[B: BootIdSource](StepClock, Copyable, Movable):
    """The host's clock: the monotonic clock of the kernel, under the boot id of `boot`."""

    var _boot: Self.B

    def __init__(out self, var boot: Self.B):
        """The host's monotonic clock, its boot id read from `boot`."""
        self._boot = boot^

    def mono_secs(self) -> UInt64:
        return now_ns() // UInt64(1_000_000_000)

    def boot_id(self) raises BootIdError -> BootId:
        return self._boot.read()

    def sleep_secs(self, secs: UInt64):
        _sleep_secs(secs)
