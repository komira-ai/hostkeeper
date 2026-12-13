# =============================================================================
# hello/record.mojo -- the hook's record: one file per key, the slot markers,
# and the lock a step holds on the directory.
# =============================================================================
#
# Port of examples/hello/src/record.rs, in the same files, so that a Rust
# hello and this one read each other's record: one file per key (`active`,
# `next`, `prepared`, `cutover`, `verified`) and the markers `slots/<slot>`,
# which the units' `ConditionPathExists` reads. A key is written whole beside
# itself and renamed over (`fs.write_file_atomic`).
#
# The lock is `hostkeeper_hook`'s locked state folder (`Held`): the folder's
# own `flock` and that of the file `lock` in it, both taken without waiting.
# `Held` also checks the folder is `root:root` 0700, its path plain and every
# folder above it root's and not writable by group or others, through a
# `StatFn` (the machine's `FdStat` in the program). The record is never
# `Held`'s `record.json`: hello keeps the Rust program's files.
# =============================================================================

from std.os import listdir, makedirs, remove, rmdir
from std.os.path import exists, isdir, lexists

from fs.atomic_write import write_file_atomic
from hostkeeper_hook import Document, Held, ReasonToken, StatFn
from json import JsonValue

from hello.failure import Failure

comptime ACTIVE = "active"
"""The slot that serves outside an update; absent on a first install."""
comptime NEXT = "next"
"""The slot the update starts."""
comptime PREPARED = "prepared"
"""`prepare` has run."""
comptime CUTOVER = "cutover"
"""`cutover` has begun."""
comptime VERIFIED = "verified"
"""`verify` has succeeded."""
comptime SLOTS = "slots"
"""The directory of the slot markers, inside the record directory."""


def keys() -> List[String]:
    """Every key of the record."""
    return [
        String(ACTIVE),
        String(NEXT),
        String(PREPARED),
        String(CUTOVER),
        String(VERIFIED),
    ]


@fieldwise_init
struct Slot(Equatable, ImplicitlyCopyable, Writable):
    """One of the two slots, `a` and `b`; one of them serves at a time."""

    var _value: Int

    comptime A = Slot(0)
    comptime B = Slot(1)

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def name(self) -> StaticString:
        """The name in the record, in the marker and in the unit."""
        if self._value == 0:
            return "a"
        return "b"

    def other(self) -> Slot:
        """The slot an update starts when `self` serves."""
        if self._value == 0:
            return Slot.B
        return Slot.A

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


@fieldwise_init
struct _LockWhy(ReasonToken):
    """The reasons `Held` asks its document for. hello never writes them: a
    record it cannot open is a failure with a detail and no reason."""

    var _value: Int

    def as_str(self) -> StaticString:
        if self._value == 0:
            return "record_locked"
        return "record_invalid"


@fieldwise_init
struct _LockOnly(Copyable, Document, Movable):
    """The type `Held` is opened with. hello takes only `Held`'s locks; it
    never loads or saves `Held`'s record."""

    var _unused: Int

    comptime SCHEMA: UInt32 = 1
    comptime Reason = _LockWhy

    @staticmethod
    def locked() -> _LockWhy:
        return _LockWhy(0)

    @staticmethod
    def state_invalid() -> _LockWhy:
        return _LockWhy(1)

    def to_json(self) raises -> JsonValue:
        raise Error("hello keeps one file per key, not record.json")

    @staticmethod
    def from_json(value: JsonValue) raises -> Self:
        raise Error("hello keeps one file per key, not record.json")


def _failure(what: String, path: String, why: String) -> Failure:
    return Failure.environment("cannot " + what + " " + path + ": " + why)


struct Record(Movable):
    """The record directory, locked for as long as this value lives."""

    var dir: String
    var _held: Held[_LockOnly]

    def __init__(out self, var dir: String, var held: Held[_LockOnly]):
        self.dir = dir^
        self._held = held^

    @staticmethod
    def open[S: StatFn](dir: String, mut stat: S) raises Failure -> Record:
        """Makes `dir` if it is missing (0700; the folders above it 0755),
        opens it and takes its locks without waiting. A directory another step
        holds, or one that cannot be made, opened or used, is a failure of
        class `environment`."""
        try:
            var held = Held[_LockOnly].open_or_make(dir, stat)
            return Record(dir.copy(), held^)
        except e:
            if e.is_lock():
                raise Failure.environment("another step holds the record")
            raise Failure.environment(
                "cannot open the record directory " + dir + ": " + String(e)
            )

    def path(self, key: String) -> String:
        return self.dir + "/" + key

    def get(self, key: String) raises Failure -> Optional[String]:
        """The text of `key`, `None` when the key is not recorded."""
        var path = self.path(key)
        if not lexists(path):
            return None
        try:
            with open(path, "r") as f:
                return Optional[String](f.read())
        except e:
            raise _failure("read", path, String(e))

    def has(self, key: String) raises Failure -> Bool:
        """Whether `key` is recorded."""
        return Bool(self.get(key))

    def slot(self, key: String) raises Failure -> Optional[Slot]:
        """The slot recorded under `key`."""
        var text = self.get(key)
        if not text:
            return None
        var word = String(text.value().strip())
        if word == "a":
            return Optional[Slot](Slot.A)
        if word == "b":
            return Optional[Slot](Slot.B)
        raise Failure.environment(
            "the record key " + key + ' holds "' + word + '", not a slot'
        )

    def set(self, key: String, value: String) raises Failure:
        """Records `key` as `value`: written whole beside the key and renamed
        over it."""
        var path = self.path(key)
        try:
            write_file_atomic(path, value.as_bytes())
        except e:
            raise _failure("write", path, String(e))

    def set_slot(self, key: String, slot: Slot) raises Failure:
        """Records the slot under `key`."""
        self.set(key, String(slot.name()))

    def remove(self, key: String) raises Failure:
        """Forgets `key`; a key that is not recorded is already forgotten."""
        _remove_file(self.path(key))

    def mark(self, slot: Slot) raises Failure:
        """Creates the marker of `slot`: the unit of a slot with no marker
        never starts."""
        var dir = self.path(SLOTS)
        var path = dir + "/" + String(slot.name())
        try:
            makedirs(dir, exist_ok=True)
            with open(path, "w") as f:
                f.write("")
        except e:
            raise _failure("create", path, String(e))

    def unmark(self, slot: Slot) raises Failure:
        """Removes the marker of `slot`."""
        _remove_file(self.path(SLOTS) + "/" + String(slot.name()))

    def remove_slots(self) raises Failure:
        """Removes the directory of the markers, when it is there; a directory
        that still holds a marker is a failure."""
        var path = self.path(SLOTS)
        if not isdir(path):
            return
        try:
            rmdir(path)
        except e:
            raise _failure("remove", path, String(e))


def _remove_file(path: String) raises Failure:
    """Removes a file; one that is not there is already removed."""
    if not lexists(path):
        return
    try:
        remove(path)
    except e:
        raise _failure("remove", path, String(e))
