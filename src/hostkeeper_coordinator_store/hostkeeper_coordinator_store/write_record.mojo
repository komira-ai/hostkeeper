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
# Not ported (service logic the store does not call): `WriteRecord::after` (the record after one more accepted write),
# `WriteAsk` and `WriteError`.
# =============================================================================

from hostkeeper_wire.version import Version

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
