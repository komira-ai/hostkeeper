# =============================================================================
# groups_marks.mojo -- the marks of each (host group, package), as the ops state keeps them.
# =============================================================================
#
# The port of the data, the serde form and the read checks of crates/hostkeeper-coordinator/src/host_groups.rs, lines
# 445-520: `GroupMarks` (the marks of one package in one group: its minimum version, last good version, halt and halt
# reports, halt generation, force, force generation and plan position; `deny_unknown_fields`, each left out of the JSON
# at its default) and `GroupsMarks` (every (group, package)'s marks by group and then by package, written without the
# entries at their default) with `is_empty`, `without_defaults` and `check`.
#
# The per-group accessors of `OpsState` (`group_marks`, `drop_group_packages`, `drop_group`, `marks_in`, `halt_in`,
# `halt_acked_in`, `halt_seen_in`, `halt_generation_in`, `edit_marks_in`, `put_marks_in`, `rollout_in`, `set_rollout_in`) are
# ported, as methods of `OpsState`, in ops_state.mojo (a Mojo struct's methods are in the struct's own file). A halt or the
# reports are copies, not references; `edit_marks_in` takes a `MarksEdit` in place of the closure; `put_marks_in` is public.
# =============================================================================

from json import JsonValue

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    expect_object,
    field_names,
    member,
    present,
    struct_object,
    u64_or,
)
from hostkeeper_coordinator_store.assignment import read_version
from hostkeeper_coordinator_store.force import ForceRecord
from hostkeeper_coordinator_store.halts import Halt, HaltAck, acks_to_json, read_acks
from hostkeeper_coordinator_store.host_groups import GroupName, is_package_name
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet
from hostkeeper_coordinator_store.role_limits import object_keys
from hostkeeper_coordinator_store.rollouts import Rollout


struct GroupsMarksError(Copyable, Equatable, Movable, Writable):
    """Why the marks of the groups are refused: the `String` of `GroupsMarks::check`."""

    var text: String

    def __init__(out self, var text: String):
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def distinct_keys(obj: JsonValue) -> List[String]:
    """The distinct member names of the object `obj` in key order: the order a serde_json map (a `BTreeMap`) hands them to
    a reader; read each with `member(obj, key, False)` for the last value of a repeated name."""
    var names = OrderedSet()
    var all = object_keys(obj)
    for i in range(len(all)):
        _ = names.insert(all[i])
    return names.keys()


struct GroupMarks(Copyable, Equatable, Movable, Writable):
    """The marks of one package in one group, each at its default left out of the JSON. `deny_unknown_fields`."""

    var min_version: Optional[Version]
    """The group's minimum version of the package, written by `Services.SetMinVersion` alone."""
    var last_good: Optional[Version]
    """The newest version that converged and baked in the group."""
    var halt: Optional[Halt]
    """The standing halt, if any."""
    var halt_acked: List[HaltAck]
    """The halt reports an operator cleared: one per host, the latest."""
    var halt_seen: List[HaltAck]
    """The other halt reports received while the standing halt stood: one per host, the latest."""
    var halt_generation: UInt64
    """How many halts an operator has cleared."""
    var force: Optional[ForceRecord]
    """The force that stands."""
    var force_generation: UInt64
    """How many times the package was forced in the group."""
    var rollout: Rollout
    """Where the group's update plan of the package stands."""

    def __init__(out self):
        """The marks that hold nothing: what `GroupMarks::default()` is."""
        self.min_version = Optional[Version]()
        self.last_good = Optional[Version]()
        self.halt = Optional[Halt]()
        self.halt_acked = List[HaltAck]()
        self.halt_seen = List[HaltAck]()
        self.halt_generation = 0
        self.force = Optional[ForceRecord]()
        self.force_generation = 0
        self.rollout = Rollout()

    def __init__(
        out self,
        var min_version: Optional[Version],
        var last_good: Optional[Version],
        var halt: Optional[Halt],
        var halt_acked: List[HaltAck],
        var halt_seen: List[HaltAck],
        halt_generation: UInt64,
        var force: Optional[ForceRecord],
        force_generation: UInt64,
        var rollout: Rollout,
    ):
        self.min_version = min_version^
        self.last_good = last_good^
        self.halt = halt^
        self.halt_acked = halt_acked^
        self.halt_seen = halt_seen^
        self.halt_generation = halt_generation
        self.force = force^
        self.force_generation = force_generation
        self.rollout = rollout^

    def is_default(self) -> Bool:
        """Whether every mark is at its default."""
        return self == Self()

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The marks `value` spells: every field optional, a member this type does not name refused."""
        var fields = String(
            "min_version? last_good? halt? halt_acked? halt_seen? halt_generation? force? force_generation? rollout?"
        )
        var obj = struct_object(value, "struct GroupMarks", fields, strict)
        deny_unknown(obj, field_names(fields.replace("?", "")))
        var marks = Self()
        var min_version = present(obj, "min_version", strict)
        if min_version:
            marks.min_version = Optional[Version](read_version(min_version.take()))
        var last_good = present(obj, "last_good", strict)
        if last_good:
            marks.last_good = Optional[Version](read_version(last_good.take()))
        var halt = present(obj, "halt", strict)
        if halt:
            marks.halt = Optional[Halt](Halt.from_json(halt.take(), strict))
        marks.halt_acked = read_acks(obj, "halt_acked", strict)
        marks.halt_seen = read_acks(obj, "halt_seen", strict)
        marks.halt_generation = u64_or(obj, "halt_generation", 0, strict)
        var force = present(obj, "force", strict)
        if force:
            marks.force = Optional[ForceRecord](ForceRecord.from_json(force.take(), strict))
        marks.force_generation = u64_or(obj, "force_generation", 0, strict)
        var rollout = member(obj, "rollout", strict)
        if rollout:
            marks.rollout = Rollout.from_json(rollout.take(), strict)
        return marks^

    def to_json(self) -> JsonValue:
        """The marks as serde writes them: the fields in declaration order, each left out at its default."""
        var w = ObjectWriter(False)
        if self.min_version:
            w.put("min_version", self.min_version.value().to_json())
        if self.last_good:
            w.put("last_good", self.last_good.value().to_json())
        if self.halt:
            w.put("halt", self.halt.value().to_json())
        w.put_unless_empty("halt_acked", acks_to_json(self.halt_acked))
        w.put_unless_empty("halt_seen", acks_to_json(self.halt_seen))
        if self.halt_generation != 0:
            w.put_u64("halt_generation", self.halt_generation)
        if self.force:
            w.put("force", self.force.value().to_json())
        if self.force_generation != 0:
            w.put_u64("force_generation", self.force_generation)
        if not self.rollout.is_empty():
            w.put("rollout", self.rollout.to_json())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.min_version == other.min_version
            and self.last_good == other.last_good
            and self.halt == other.halt
            and self.halt_acked == other.halt_acked
            and self.halt_seen == other.halt_seen
            and self.halt_generation == other.halt_generation
            and self.force == other.force
            and self.force_generation == other.force_generation
            and self.rollout == other.rollout
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "GroupMarks { halt_acked: ", len(self.halt_acked), ", halt_seen: ", len(self.halt_seen),
            ", halt_generation: ", self.halt_generation, ", force_generation: ", self.force_generation, " }",
        )


struct GroupsMarks(Copyable, Equatable, Movable, Writable):
    """The marks of every (group, package) that has any, by group and then by package: the part of the ops state that is
    the groups'. Written without the entries at their default (`without_defaults`), which the code reads the same as
    absent."""

    var groups: OrderedMap[OrderedMap[GroupMarks]]
    """The packages' marks of each group, the outer key a group's name (`GroupName.as_str`), the inner a package's."""

    def __init__(out self):
        """No marks at all: what `GroupsMarks::default()` is."""
        self.groups = OrderedMap[OrderedMap[GroupMarks]]()

    def __init__(out self, var groups: OrderedMap[OrderedMap[GroupMarks]]):
        self.groups = groups^

    def is_empty(self) -> Bool:
        """Whether no (group, package) has a mark other than its default."""
        for i in range(len(self.groups)):
            var packages = self.groups.value_at(i)
            for j in range(len(packages)):
                if not packages.value_at(j).is_default():
                    return False
        return True

    def without_defaults(self) -> Self:
        """The marks with every entry at its default left out, and every group left with none: the code reads a missing
        entry as its default, and a backend that stores none gives this back."""
        var out = OrderedMap[OrderedMap[GroupMarks]]()
        for i in range(len(self.groups)):
            var packages = self.groups.value_at(i)
            var kept = OrderedMap[GroupMarks]()
            for j in range(len(packages)):
                var marks = packages.value_at(j)
                if not marks.is_default():
                    _ = kept.insert(packages.key_at(j), marks^)
            if len(kept) > 0:
                _ = out.insert(self.groups.key_at(i), kept^)
        return Self(out^)

    def check(self) raises GroupsMarksError:
        """Whether every package named is a package's name: refused with the (group, package) whose package is not."""
        for i in range(len(self.groups)):
            var packages = self.groups.value_at(i)
            for j in range(len(packages)):
                var package = packages.key_at(j)
                if not is_package_name(package):
                    raise GroupsMarksError(
                        String("host group ") + self.groups.key_at(i) + ": " + debug_str(package)
                        + " is not a package name"
                    )

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The marks a JSON object holds: group name to a map of package to marks. A group name that is no group name is
        refused with `BadGroupName`'s text; a repeated key is its last value; the entries are not checked."""
        expect_object(value, "a map")
        var out = OrderedMap[OrderedMap[GroupMarks]]()
        var names = distinct_keys(value)
        for i in range(len(names)):
            var name: GroupName
            try:
                name = GroupName.parse(names[i])
            except e:
                raise JsonError(String(e))
            var found = member(value, names[i], False)
            var table = found.take()
            expect_object(table, "a map")
            var packages = OrderedMap[GroupMarks]()
            var keys = distinct_keys(table)
            for j in range(len(keys)):
                var one = member(table, keys[j], False)
                _ = packages.insert(keys[j], GroupMarks.from_json(one.take(), strict))
            _ = out.insert(name.as_str(), packages^)
        return Self(out^)

    def to_json(self) -> JsonValue:
        """The marks as serde writes them, `without_defaults`: a map of group to a map of package to marks."""
        var kept = self.without_defaults()
        var w = ObjectWriter(True)
        for i in range(len(kept.groups)):
            var packages = kept.groups.value_at(i)
            var inner = ObjectWriter(True)
            for j in range(len(packages)):
                inner.put(packages.key_at(j), packages.value_at(j).to_json())
            w.put(kept.groups.key_at(i), inner^.build())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.groups == other.groups

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("GroupsMarks { groups: ", len(self.groups), " }")
