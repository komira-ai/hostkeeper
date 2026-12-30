# =============================================================================
# maintenance_store.mojo -- the maintenance record in its directory: read, written durably, set aside when it is corrupt.
# =============================================================================
#
# The port of record.rs lines 248-426 of crates/hostkeeper-steps/src/maintenance/ (`MaintenanceLoaded`,
# `MaintenanceRecordError`, `MaintenanceStore`). `save` checks the record (`INVALID`), refuses to write over a record of a
# newer schema or one that does not read, then writes `maintenance-record.json` as `_sys.write_atomic` does (temporary file,
# fsync, rename, directory fsync); `load` reads it (a schema above `MAINTENANCE_SCHEMA` is `NEWER`, never changed; a value
# that does not parse, does not read or breaks `check` is `CORRUPT`); `clear_record` renames a corrupt record to
# `maintenance-record.json.corrupt` and fsyncs the directory.
#
# Deviations from the Rust:
#   * the test seam is the step record's `CrashGate` (`record_store`), asked at `BEFORE_WRITE(n)` and `AFTER_WRITE(n)` with the
#     record path, as `RecordStore` does; the closure of the Rust is that data;
#   * `MaintenanceStore` is a handle: its copies share the count of writes (Rust moves the one store; the `AtomicU64` becomes
#     an `ArcPointer` of a plain counter, the daemon being threaded only through the sequencer's lock);
#   * the `IO` kind carries the `IoError` with its errno; `CORRUPT` carries serde's / komira's message text; `end of input`
#     (komira's) stands where serde says `EOF while parsing a value`;
#   * a record file that is not UTF-8 is `CORRUPT("invalid unicode code point")` as `RecordStore.load` does;
#   * `MaintenanceStore.beside` works on the text of the path as `Path::parent` does: `/a/b/c` gives `/a/b`, `/a` gives `/`,
#     `a` gives the empty parent (so the directory is the relative `maintenance`), and `/` has none (the directory is
#     `/maintenance`).
# =============================================================================

from std.memory import ArcPointer

from json import JsonValue

from hostkeeper_steps._json import parse
from hostkeeper_steps._sys import IoError, fsync_dir, join, read_file, rename, write_atomic
from hostkeeper_steps._text import is_utf8
from hostkeeper_steps.maintenance_json import maintenance_newer_schema, record_from_value, record_to_pretty
from hostkeeper_steps.maintenance_record import (
    InvalidRecord,
    MAINTENANCE_CORRUPT_FILE,
    MAINTENANCE_DIR,
    MAINTENANCE_RECORD_FILE,
    MaintenanceRecord,
)
from hostkeeper_steps.record import CrashPoint
from hostkeeper_steps.record_store import CrashGate


struct MaintenanceLoaded(Copyable, Equatable, Movable):
    """What the maintenance directory holds."""

    comptime ABSENT: Int = 0
    """No record."""
    comptime CURRENT: Int = 1
    """A record this binary reads."""
    comptime NEWER: Int = 2
    """A record written by a newer binary: read, never changed."""
    var kind: Int
    """Which: `ABSENT`, `CURRENT` or `NEWER`."""
    var record: Optional[MaintenanceRecord]
    """`CURRENT`: the record."""
    var schema: UInt64
    """`NEWER`: its schema."""

    def __init__(out self, kind: Int, var record: Optional[MaintenanceRecord], schema: UInt64):
        self.kind = kind
        self.record = record^
        self.schema = schema

    @staticmethod
    def absent() -> Self:
        return Self(Self.ABSENT, None, UInt64(0))

    @staticmethod
    def current(var record: MaintenanceRecord) -> Self:
        return Self(Self.CURRENT, Optional[MaintenanceRecord](record^), UInt64(0))

    @staticmethod
    def newer(schema: UInt64) -> Self:
        return Self(Self.NEWER, None, schema)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.CURRENT:
            return self.record.value() == other.record.value()
        if self.kind == Self.NEWER:
            return self.schema == other.schema
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct MaintenanceRecordError(Copyable, Equatable, Movable, Writable):
    """Why the record could not be read, written or set aside."""

    comptime IO: Int = 0
    """The maintenance directory or a file in it cannot be used."""
    comptime CORRUPT: Int = 1
    """The record does not read, or breaks a rule of `MaintenanceRecord.check`: it is not written over, and only
    `clear_record` sets it aside."""
    comptime NEWER: Int = 2
    """The record is of a newer schema: it is not written over and not set aside."""
    comptime INVALID: Int = 3
    """`save` of a record that breaks a rule of `check`: nothing is written."""
    comptime READS: Int = 4
    """`clear_record` of a record that reads."""
    comptime ABSENT: Int = 5
    """`clear_record` with no record."""
    comptime CRASHED: Int = 6
    """A test gate stopped the writer here, as a crash would."""
    var kind: Int
    """Which: `IO` ... `CRASHED`."""
    var io: IoError
    """`IO`: the error, with its errno."""
    var text: String
    """`CORRUPT`: why the record does not read."""
    var schema: UInt64
    """`NEWER`: the record's schema."""
    var invalid: InvalidRecord
    """`INVALID`: the broken rule."""
    var point: CrashPoint
    """`CRASHED`: where the gate stopped."""

    def __init__(
        out self,
        kind: Int,
        io: IoError,
        text: String,
        schema: UInt64,
        invalid: InvalidRecord,
        point: CrashPoint,
    ):
        self.kind = kind
        self.io = io.copy()
        self.text = text.copy()
        self.schema = schema
        self.invalid = invalid.copy()
        self.point = point

    @staticmethod
    def _of(kind: Int) -> Self:
        return Self(
            kind,
            IoError.other(String()),
            String(),
            UInt64(0),
            InvalidRecord.no_kinds(),
            CrashPoint.before_write(UInt64(0)),
        )

    @staticmethod
    def from_io(io: IoError) -> Self:
        """An I/O error, converted as `#[from]` does."""
        var out = Self._of(Self.IO)
        out.io = io.copy()
        return out^

    @staticmethod
    def corrupt(text: String) -> Self:
        """The record does not read, for the reason `text`."""
        var out = Self._of(Self.CORRUPT)
        out.text = text.copy()
        return out^

    @staticmethod
    def newer(schema: UInt64) -> Self:
        """The record on disk has the schema `schema`, above this binary's."""
        var out = Self._of(Self.NEWER)
        out.schema = schema
        return out^

    @staticmethod
    def invalid_record(invalid: InvalidRecord) -> Self:
        """The record to write breaks the rule `invalid`."""
        var out = Self._of(Self.INVALID)
        out.invalid = invalid.copy()
        return out^

    @staticmethod
    def reads() -> Self:
        return Self._of(Self.READS)

    @staticmethod
    def absent() -> Self:
        return Self._of(Self.ABSENT)

    @staticmethod
    def crashed(point: CrashPoint) -> Self:
        """The gate stopped the writer at `point`."""
        var out = Self._of(Self.CRASHED)
        out.point = point
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write("cannot use the maintenance directory: ", self.io)
        elif self.kind == Self.CORRUPT:
            writer.write("the maintenance record is not readable: ", self.text)
        elif self.kind == Self.NEWER:
            writer.write(
                "the maintenance record has schema ", self.schema, ", of a newer hostkeeper; it is left as it is"
            )
        elif self.kind == Self.INVALID:
            writer.write("the maintenance record is not written: ", self.invalid)
        elif self.kind == Self.READS:
            writer.write("the maintenance record reads; only one that does not is set aside")
        elif self.kind == Self.ABSENT:
            writer.write("there is no maintenance record")
        else:
            writer.write("stopped at ", self.point)


struct _Writes(Movable):
    var n: UInt64

    def __init__(out self):
        self.n = 0


def _parent(path: String) -> Optional[String]:
    """`Path::parent` of the text `path`: none for `/` and for the empty path, the empty text for a name with no `/`."""
    var bytes = path.as_bytes()
    var end = len(bytes)
    while end > 1 and bytes[end - 1] == UInt8(0x2F):
        end -= 1
    if end == 0 or (end == 1 and bytes[0] == UInt8(0x2F)):
        return None
    var cut = -1
    for i in range(end):
        if bytes[i] == UInt8(0x2F):
            cut = i
    if cut < 0:
        return Optional[String](String())
    var stop = cut
    while stop > 0 and bytes[stop - 1] == UInt8(0x2F):
        stop -= 1
    if stop == 0:
        return Optional[String](String("/"))
    return Optional[String](String(path[byte=:stop]))


struct MaintenanceStore(Copyable, Movable):
    """The maintenance record in its directory. A handle: its copies share the count of writes."""

    var _dir: String
    var _gate: Optional[CrashGate]
    var _writes: ArcPointer[_Writes]

    def __init__(out self, dir: String):
        """The store in `dir`, which exists."""
        self._dir = dir.copy()
        self._gate = None
        self._writes = ArcPointer[_Writes](_Writes())

    @staticmethod
    def beside(state_dir: String) -> Self:
        """The store of the daemon whose state directory is `state_dir`: `MAINTENANCE_DIR` beside it (in its parent; in the
        root for a state directory that has none). A state directory that is a bare name has the empty parent, so the
        directory is the relative `maintenance`."""
        var parent = _parent(state_dir)
        var base = state_dir.copy()
        if parent:
            base = parent.value().copy()
        if base.byte_length() == 0:
            return Self(String(MAINTENANCE_DIR))
        return Self(join(base, String(MAINTENANCE_DIR)))

    def with_crash_gate(var self, gate: CrashGate) -> Self:
        """The same store, stopped wherever `gate` says: the seam of the crash-and-resume tests."""
        self._gate = Optional[CrashGate](gate.copy())
        return self^

    def dir(self) -> String:
        """The directory the store keeps its record in."""
        return self._dir.copy()

    def record_path(self) -> String:
        """The record's file: `dir()/maintenance-record.json`."""
        return join(self._dir, String(MAINTENANCE_RECORD_FILE))

    def load(self) raises MaintenanceRecordError -> MaintenanceLoaded:
        """Reads the record: absent, current (parsed and checked) or newer; one that does not read is `CORRUPT`."""
        var bytes: List[UInt8]
        try:
            bytes = read_file(self.record_path())
        except e:
            if e.kind == IoError.NOT_FOUND:
                return MaintenanceLoaded.absent()
            raise MaintenanceRecordError.from_io(e)
        if not is_utf8(Span(bytes)):
            raise MaintenanceRecordError.corrupt("invalid unicode code point")
        var value: JsonValue
        try:
            value = parse(String(unsafe_from_utf8=Span(bytes)))
        except e:
            raise MaintenanceRecordError.corrupt(String(e))
        var schema = maintenance_newer_schema(value)
        if schema:
            return MaintenanceLoaded.newer(schema.value())
        var record: MaintenanceRecord
        try:
            record = record_from_value(value)
        except e:
            raise MaintenanceRecordError.corrupt(String(e))
        try:
            record.check()
        except e:
            raise MaintenanceRecordError.corrupt(String(e))
        return MaintenanceLoaded.current(record^)

    def save(self, record: MaintenanceRecord) raises MaintenanceRecordError:
        """Writes the record, durably, over an absent record or one that reads. A record that breaks a rule of `check` is not
        written (`INVALID`); a record on disk of a newer schema (`NEWER`) or one that does not read (`CORRUPT`) is refused
        and left as it is."""
        try:
            record.check()
        except e:
            raise MaintenanceRecordError.invalid_record(e^)
        var loaded = self.load()
        if loaded.kind == MaintenanceLoaded.NEWER:
            raise MaintenanceRecordError.newer(loaded.schema)
        self._writes[].n += 1
        var n = self._writes[].n
        self._cross(CrashPoint.before_write(n))
        var bytes: List[UInt8]
        try:
            bytes = record_to_pretty(record)
        except e:
            raise MaintenanceRecordError.from_io(IoError.other(String(e)))
        try:
            write_atomic(self._dir, String(MAINTENANCE_RECORD_FILE), Span(bytes))
        except e:
            raise MaintenanceRecordError.from_io(e)
        self._cross(CrashPoint.after_write(n))

    def clear_record(self) raises MaintenanceRecordError -> String:
        """Sets aside a record that does not read: renames it to `MAINTENANCE_CORRUPT_FILE` (an earlier one is replaced) and
        fsyncs the directory, so that a new turn can be written and what broke can still be read. Returns why it did not
        read. An absent record (`ABSENT`), one that reads (`READS`) and one of a newer schema (`NEWER`) are refused and not
        touched."""
        var why = String()
        var corrupt = False
        var loaded = MaintenanceLoaded.absent()
        try:
            loaded = self.load()
        except e:
            if e.kind != MaintenanceRecordError.CORRUPT:
                raise e^
            corrupt = True
            why = e.text.copy()
        if not corrupt:
            if loaded.kind == MaintenanceLoaded.ABSENT:
                raise MaintenanceRecordError.absent()
            if loaded.kind == MaintenanceLoaded.CURRENT:
                raise MaintenanceRecordError.reads()
            raise MaintenanceRecordError.newer(loaded.schema)
        try:
            rename(self.record_path(), join(self._dir, String(MAINTENANCE_CORRUPT_FILE)))
        except e:
            raise MaintenanceRecordError.from_io(e)
        try:
            fsync_dir(self._dir)
        except e:
            raise MaintenanceRecordError.from_io(e)
        return why^

    def _cross(self, point: CrashPoint) raises MaintenanceRecordError:
        if self._gate:
            if self._gate.value().cross(point, self.record_path()):
                raise MaintenanceRecordError.crashed(point)
