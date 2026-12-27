# =============================================================================
# rollouts.mojo -- where a service's update plan stands, as the ops state keeps it.
# =============================================================================
#
# The port of the data and the serde form of crates/hostkeeper-coordinator/src/rollouts.rs: `Rollout` (the desired
# version the position is for, the stages entered, the hosts done and the operator's pause; every field left out when
# it holds nothing) and `Pause` (the operator's token name and the reason). Neither denies unknown fields.
#
# Not ported, because the store does not call them: `Rollout::entered_for` (a count over a service's plan), `advance`,
# `kept`, `entered` and the operator calls of the file (`Rollouts.Advance`, `Pause` and `Resume`), which are service logic.
# =============================================================================

from json import JsonValue

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    json_strings,
    member,
    present,
    read_string_list,
    req_string,
    struct_object,
    u32_or,
)
from hostkeeper_coordinator_store.assignment import read_version
from hostkeeper_coordinator_store.ordered import OrderedSet


struct Pause(Copyable, Equatable, Movable, Writable):
    """An operator's pause of a plan."""

    var by: String
    """The name of the operator's token."""
    var reason: String
    """Why."""

    def __init__(out self, var by: String, var reason: String):
        self.by = by^
        self.reason = reason^

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The pause `value` spells: `by` and `reason`, both required."""
        var obj = struct_object(value, "struct Pause", "by reason", strict)
        var by = req_string(obj, "by", strict)
        var reason = req_string(obj, "reason", strict)
        return Self(by^, reason^)

    def to_json(self) -> JsonValue:
        """The pause as serde writes it."""
        var w = ObjectWriter(False)
        w.put_string("by", self.by)
        w.put_string("reason", self.reason)
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.by == other.by and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Pause { by: ", debug_str(self.by), ", reason: ", debug_str(self.reason), " }")


struct Rollout(Copyable, Equatable, Movable, Writable):
    """Where the update plan of a service stands. Every field is left out of the JSON when it holds nothing."""

    var version: Optional[Version]
    """The desired version the position is for."""
    var entered: UInt32
    """How far the plan has entered: one past the first stage of the rollout file of the last stage it entered."""
    var done: OrderedSet
    """The hosts, by node id, that had rolled when the plan entered its last stage."""
    var paused: Optional[Pause]
    """The operator's pause, if one stands."""

    def __init__(out self):
        """The position that holds nothing: what `Rollout::default()` is."""
        self.version = Optional[Version]()
        self.entered = 0
        self.done = OrderedSet()
        self.paused = Optional[Pause]()

    def __init__(out self, var version: Optional[Version], entered: UInt32, var done: OrderedSet, var paused: Optional[Pause]):
        self.version = version^
        self.entered = entered
        self.done = done^
        self.paused = paused^

    def is_empty(self) -> Bool:
        """Whether it holds nothing: no entry is kept for it."""
        return self == Self()

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The position `value` spells: every field optional; an unknown member is skipped."""
        var obj = struct_object(value, "struct Rollout", "version? entered? done? paused?", strict)
        var version = Optional[Version]()
        var found = present(obj, "version", strict)
        if found:
            version = Optional[Version](read_version(found.take()))
        var entered = u32_or(obj, "entered", 0, strict)
        var done = OrderedSet()
        var listed = member(obj, "done", strict)
        if listed:
            var names = read_string_list(listed.take())
            for i in range(len(names)):
                _ = done.insert(names[i])
        var paused = Optional[Pause]()
        var pause = present(obj, "paused", strict)
        if pause:
            paused = Optional[Pause](Pause.from_json(pause.take(), strict))
        return Self(version^, entered, done^, paused^)

    def to_json(self) -> JsonValue:
        """The position as serde writes it: each field in declaration order, left out when it holds nothing."""
        var w = ObjectWriter(False)
        if self.version:
            w.put("version", self.version.value().to_json())
        if self.entered != 0:
            w.put_u32("entered", self.entered)
        w.put_unless_empty("done", json_strings(self.done.keys()))
        if self.paused:
            w.put("paused", self.paused.value().to_json())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.entered == other.entered
            and self.done == other.done
            and self.paused == other.paused
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Rollout { entered: ", self.entered, ", done: ", len(self.done))
        if self.version:
            writer.write(", version: ", self.version.value())
        if self.paused:
            writer.write(", paused: ", self.paused.value())
        writer.write(" }")
