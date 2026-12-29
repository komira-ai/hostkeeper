# =============================================================================
# write_record.mojo -- how the store records a service's writes.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/write_record.rs: `WriteId` (a writer's own id for one
# write: 1 to 128 visible ASCII characters), `Replaced` (the version and minimums a change of version replaced) and
# `WriteRecord` (the generation, one more for every accepted write; the version and minimums the last change of version
# replaced; the write id of the last write). The Postgres store keeps them in the columns `generation`, `write_id`,
# `replaced_version` and `replaced_min_up` of `desired`.
#
# Also ported, for the desired-state store: `WriteRecord.after` (the record after one more accepted write), `WriteAsk`
# (what a write asks of the record: `if_generation` and a write id) and `WriteError`.
#
# Difference from the Rust code: `WriteRecord::after` takes the old state as `Option<&Desired>` and the new one as
# `&Desired`; `Desired` is in desired.mojo, which imports this module, so `after` takes what it reads of them: the
# version and minimums the old state held (`Replaced`, none for a service never set) and the new version.
# =============================================================================

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store.errors import StoreError
from hostkeeper_coordinator_store.role_limits import RoleLimits

comptime MAX_WRITE_ID: Int = 128
"""`write_record::MAX_WRITE_ID`: the most characters a write id has."""


struct BadWriteId(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A write id that breaks its rule."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("a write id is 1 to 128 visible ASCII characters")


struct WriteId(Copyable, Equatable, Movable, Writable):
    """A writer's own id for one write: 1 to `MAX_WRITE_ID` visible ASCII characters (`!` to `~`)."""

    var _text: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a text that keeps the rule."""
        self._text = _checked.copy()

    @staticmethod
    def parse(text: String) raises BadWriteId -> Self:
        """`text` as a write id, or `BadWriteId` when it is empty, longer than `MAX_WRITE_ID` bytes, or holds a
        byte that is not visible ASCII (a space among them)."""
        var bytes = text.as_bytes()
        if len(bytes) == 0 or len(bytes) > MAX_WRITE_ID:
            raise BadWriteId()
        for i in range(len(bytes)):
            var b = Int(bytes[i])
            if b < 33 or b > 126:
                raise BadWriteId()
        return Self(_checked=text)

    def as_str(self) -> String:
        """The id as the writer sent it."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


struct Replaced(Copyable, Equatable, Movable):
    """The version and minimums a change of version replaced."""

    var version: Version
    """The version before the change."""
    var min_up: RoleLimits
    """Its minimums, as they were held."""

    def __init__(out self, var version: Version, var min_up: RoleLimits):
        self.version = version^
        self.min_up = min_up^

    def __eq__(self, other: Self) -> Bool:
        return self.version == other.version and self.min_up == other.min_up

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct WriteRecord(Copyable, Equatable, Movable):
    """How the store records a service's writes. The default (generation 0, nothing else) is the record of a service
    never written, and is not stored."""

    var generation: UInt64
    """One more for every accepted write; 0 before the first."""
    var replaced: Optional[Replaced]
    """The version and minimums the last change of version replaced; none until a second version is set."""
    var write_id: Optional[WriteId]
    """The write id of the last write; none when it had none."""

    def __init__(out self):
        """The record of a service never written."""
        self.generation = 0
        self.replaced = Optional[Replaced]()
        self.write_id = Optional[WriteId]()

    def __init__(out self, generation: UInt64, var replaced: Optional[Replaced], var write_id: Optional[WriteId]):
        self.generation = generation
        self.replaced = replaced^
        self.write_id = write_id^

    def __eq__(self, other: Self) -> Bool:
        if self.generation != other.generation:
            return False
        if Bool(self.replaced) != Bool(other.replaced):
            return False
        if self.replaced and self.replaced.value() != other.replaced.value():
            return False
        if Bool(self.write_id) != Bool(other.write_id):
            return False
        if self.write_id and self.write_id.value() != other.write_id.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def after(self, old: Optional[Replaced], to: Version, var id: Optional[WriteId]) -> WriteRecord:
        """The record after one more accepted write of the version `to` over the state `old` (its version and minimums;
        none for a service never set), with the write id `id`: the generation one more (it saturates), the replaced
        version and minimums those of `old` when the version changed, and otherwise as they were."""
        var replaced = self.replaced.copy()
        if old and old.value().version != to:
            replaced = Optional[Replaced](old.value().copy())
        var generation = self.generation
        if generation != UInt64.MAX:
            generation += 1
        return WriteRecord(generation, replaced^, id^)


struct WriteError(Copyable, Equatable, Movable, Writable):
    """Why a write is refused (`WriteError`): `CONFLICT` (the generation is not the one asked), `UNRECORDED` (the store
    keeps no write records) or `STORE` (the store failed)."""

    comptime CONFLICT: UInt8 = 0
    comptime UNRECORDED: UInt8 = 1
    comptime STORE: UInt8 = 2

    var kind: UInt8
    var asked: UInt64
    var now: UInt64
    var store: StoreError

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.asked = 0
        self.now = 0
        self.store = StoreError(StoreError.IO)

    @staticmethod
    def conflict(asked: UInt64, now: UInt64) -> Self:
        """`generation_conflict: the service's generation is <now>, not <asked>`."""
        var e = Self(Self.CONFLICT)
        e.asked = asked
        e.now = now
        return e^

    @staticmethod
    def unrecorded() -> Self:
        """`the desired-state store keeps no generation or write id`."""
        return Self(Self.UNRECORDED)

    @staticmethod
    def of_store(why: StoreError) -> Self:
        """`Store(#[from] StoreError)`: transparent."""
        var e = Self(Self.STORE)
        e.store = why.copy()
        return e^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.asked == other.asked
            and self.now == other.now
            and self.store == other.store
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.CONFLICT:
            writer.write("generation_conflict: the service's generation is ", self.now, ", not ", self.asked)
        elif self.kind == Self.UNRECORDED:
            writer.write("the desired-state store keeps no generation or write id")
        else:
            writer.write(self.store)


struct WriteAsk(Copyable, Equatable, Movable):
    """What a write asks of the service's record: to be made only over a generation, and its own write id."""

    var if_generation: Optional[UInt64]
    """The generation the write is made over: refused when the service's is another."""
    var write_id: Optional[WriteId]
    """The writer's id for the write, kept as the last write's."""

    def __init__(out self):
        """A write that asks nothing."""
        self.if_generation = Optional[UInt64]()
        self.write_id = Optional[WriteId]()

    def __init__(out self, var if_generation: Optional[UInt64], var write_id: Optional[WriteId]):
        self.if_generation = if_generation^
        self.write_id = write_id^

    def needs_records(self) -> Bool:
        """Whether the write asks for what only a store that keeps write records can give."""
        return Bool(self.if_generation) or Bool(self.write_id)

    def admits(self, now: UInt64) raises WriteError:
        """Whether the write may be made over the service's generation `now`: `CONFLICT` naming both numbers when it
        asked for another."""
        if self.if_generation and self.if_generation.value() != now:
            raise WriteError.conflict(self.if_generation.value(), now)

    def __eq__(self, other: Self) -> Bool:
        return self.if_generation == other.if_generation and self.write_id == other.write_id

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
