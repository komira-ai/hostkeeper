# =============================================================================
# assignment.mojo -- an operator's assignments of one service, as the ops state keeps them.
# =============================================================================
#
# The port of the data and the serde form of crates/hostkeeper-coordinator/src/assignment.rs: `Entry` (include or
# exclude, snake case) and `ServiceAssignments` (the entries of roles and hosts, the minimum versions set for them, the
# uninstall intents and their generation; `deny_unknown_fields`, every field with a default and left out when empty).
# It also holds `read_version`, the reader of a `Version` from a JSON value that the records of this package share.
#
# `entry_count` (`len`), `forget_host` and `uninstall_order` are here too, for the changes of the fleet's assignment
# (hostkeeper_coordinator_fleet, which tests them). Not ported, because the store does not call them: `MAX_ENTRIES`, `none`,
# `Placement`, `by_rollout`, `assigned`, `effective_min_version`, `Scope`, `Known`, `Change`, `NotAssigned`, `apply`,
# `set_min_version` and `roles_of` (the service layer's logic over a rollout file's `ServiceDef`; the fleet package's).
# =============================================================================

from json import JsonValue

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    expect_object,
    field_names,
    member,
    read_u64,
    struct_object,
    unknown_variant,
    variant_name,
    u64_or,
)
from hostkeeper_coordinator_store.ordered import OrderedMap


def read_version(value: JsonValue) raises JsonError -> Version:
    """The `Version` a JSON string holds; a value that is no string, or a text that breaks the version rule, is refused
    with the words of `Version::from_json`."""
    try:
        return Version.from_json(value)
    except e:
        raise JsonError(String(e))


struct Entry(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What an operator's entry does to its scope."""

    var _index: Int

    comptime INCLUDE = Entry(0)
    """The service is assigned to the scope."""
    comptime EXCLUDE = Entry(1)
    """The service is taken off the scope, though the rollout file or a role assigns it."""

    def __init__(out self, index: Int):
        self._index = index

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The entry `value` spells: `"include"` or `"exclude"`."""
        var name = variant_name(value)
        if name == "include":
            return Self.INCLUDE
        if name == "exclude":
            return Self.EXCLUDE
        raise unknown_variant(name, field_names("include exclude"))

    def as_str(self) -> String:
        """The spelling: `include` or `exclude`."""
        if self._index == 0:
            return String("include")
        return String("exclude")

    def to_json(self) -> JsonValue:
        """The entry as a JSON string."""
        return JsonValue.from_string(self.as_str())

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        if self._index == 0:
            writer.write("Include")
        else:
            writer.write("Exclude")


def _member_name(obj: JsonValue, i: Int) raises JsonError -> String:
    """The name of the `i`-th member of the object `obj`."""
    try:
        return obj.key_at(i)
    except e:  # Does not raise: `i` is below the member count.
        raise JsonError(String(e))


def _member_value(obj: JsonValue, i: Int) raises JsonError -> JsonValue:
    """The value of the `i`-th member of the object `obj`."""
    try:
        return obj.value_at(i)
    except e:  # Does not raise: `i` is below the member count.
        raise JsonError(String(e))


def _map_of(obj: JsonValue, key: String, strict: Bool) raises JsonError -> Optional[JsonValue]:
    """The object a `BTreeMap` field with a default reads: none when the field is absent, refused when it is no object
    (`null` included)."""
    var found = member(obj, key, strict)
    if found:
        expect_object(found.value(), "a map")
    return found^


def _entries(obj: JsonValue, key: String, strict: Bool) raises JsonError -> OrderedMap[Entry]:
    var out = OrderedMap[Entry]()
    var found = _map_of(obj, key, strict)
    if found:
        var map = found.take()
        for i in range(map.num_members()):
            _ = out.insert(_member_name(map, i), Entry.from_json(_member_value(map, i)))
    return out^


def _versions(obj: JsonValue, key: String, strict: Bool) raises JsonError -> OrderedMap[Version]:
    var out = OrderedMap[Version]()
    var found = _map_of(obj, key, strict)
    if found:
        var map = found.take()
        for i in range(map.num_members()):
            _ = out.insert(_member_name(map, i), read_version(_member_value(map, i)))
    return out^


def _generations(obj: JsonValue, key: String, strict: Bool) raises JsonError -> OrderedMap[UInt64]:
    var out = OrderedMap[UInt64]()
    var found = _map_of(obj, key, strict)
    if found:
        var map = found.take()
        for i in range(map.num_members()):
            _ = out.insert(_member_name(map, i), read_u64(_member_value(map, i)))
    return out^


def _entries_json(map: OrderedMap[Entry]) -> JsonValue:
    var w = ObjectWriter(True)
    for i in range(len(map)):
        w.put(map.key_at(i), map.value_at(i).to_json())
    return w^.build()


def _versions_json(map: OrderedMap[Version]) -> JsonValue:
    var w = ObjectWriter(True)
    for i in range(len(map)):
        w.put(map.key_at(i), map.value_at(i).to_json())
    return w^.build()


def _generations_json(map: OrderedMap[UInt64]) -> JsonValue:
    var w = ObjectWriter(True)
    for i in range(len(map)):
        w.put_u64(map.key_at(i), map.value_at(i))
    return w^.build()


struct ServiceAssignments(Copyable, Equatable, Movable, Writable):
    """The operator's assignments of one service."""

    var roles: OrderedMap[Entry]
    """The entries of roles, by role name."""
    var hosts: OrderedMap[Entry]
    """The entries of hosts, by node id; they stand before the role's."""
    var role_min_versions: OrderedMap[Version]
    """The minimum versions set for roles, by role name."""
    var host_min_versions: OrderedMap[Version]
    """The minimum versions set for hosts, by node id."""
    var uninstall: OrderedMap[UInt64]
    """The hosts ordered to uninstall the service, by node id, each with the generation of the `Unassign` that ordered it."""
    var uninstall_generation: UInt64
    """How many `Unassign` calls with `uninstall` have ordered hosts to uninstall the service."""

    def __init__(out self):
        """No assignment at all: what `ServiceAssignments::default()` is."""
        self.roles = OrderedMap[Entry]()
        self.hosts = OrderedMap[Entry]()
        self.role_min_versions = OrderedMap[Version]()
        self.host_min_versions = OrderedMap[Version]()
        self.uninstall = OrderedMap[UInt64]()
        self.uninstall_generation = 0

    def __init__(
        out self,
        var roles: OrderedMap[Entry],
        var hosts: OrderedMap[Entry],
        var role_min_versions: OrderedMap[Version],
        var host_min_versions: OrderedMap[Version],
        var uninstall: OrderedMap[UInt64],
        uninstall_generation: UInt64,
    ):
        self.roles = roles^
        self.hosts = hosts^
        self.role_min_versions = role_min_versions^
        self.host_min_versions = host_min_versions^
        self.uninstall = uninstall^
        self.uninstall_generation = uninstall_generation

    def is_empty(self) -> Bool:
        """Whether it holds nothing, so the ops state need not keep it."""
        return self == Self()

    def entry_count(self) -> Int:
        """How many entries it holds, as `MAX_ENTRIES` counts them (`len`): the roles, hosts, minimum versions and
        uninstall intents; the generation is not one."""
        return (
            len(self.roles)
            + len(self.hosts)
            + len(self.role_min_versions)
            + len(self.host_min_versions)
            + len(self.uninstall)
        )

    def forget_host(mut self, node_id: String):
        """Drops every entry of the host `node_id`: its own assignment or exclusion, its minimum version, and an
        uninstall it is ordered; a role's entries, which the host's role matches, stay (`Hosts.Retire`)."""
        _ = self.hosts.remove(node_id)
        _ = self.host_min_versions.remove(node_id)
        _ = self.uninstall.remove(node_id)

    def uninstall_order(self, node_id: String) -> Optional[String]:
        """The order id of the uninstall the host `node_id` is ordered, if it is: `uninstall-<generation>`."""
        var generation = self.uninstall.get(node_id)
        if not generation:
            return Optional[String]()
        return Optional[String](String("uninstall-", generation.value()))

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The assignments `value` spells: every field optional, an unknown member refused."""
        var fields = String("roles? hosts? role_min_versions? host_min_versions? uninstall? uninstall_generation?")
        var obj = struct_object(value, "struct ServiceAssignments", fields, strict)
        deny_unknown(obj, field_names(fields.replace("?", "")))
        var roles = _entries(obj, "roles", strict)
        var hosts = _entries(obj, "hosts", strict)
        var role_min_versions = _versions(obj, "role_min_versions", strict)
        var host_min_versions = _versions(obj, "host_min_versions", strict)
        var uninstall = _generations(obj, "uninstall", strict)
        var generation = u64_or(obj, "uninstall_generation", 0, strict)
        return Self(roles^, hosts^, role_min_versions^, host_min_versions^, uninstall^, generation)

    def to_json(self) -> JsonValue:
        """The assignments as serde writes them: each field in declaration order, left out when empty or zero."""
        var w = ObjectWriter(False)
        w.put_unless_empty("roles", _entries_json(self.roles))
        w.put_unless_empty("hosts", _entries_json(self.hosts))
        w.put_unless_empty("role_min_versions", _versions_json(self.role_min_versions))
        w.put_unless_empty("host_min_versions", _versions_json(self.host_min_versions))
        w.put_unless_empty("uninstall", _generations_json(self.uninstall))
        if self.uninstall_generation != 0:
            w.put_u64("uninstall_generation", self.uninstall_generation)
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.roles == other.roles
            and self.hosts == other.hosts
            and self.role_min_versions == other.role_min_versions
            and self.host_min_versions == other.host_min_versions
            and self.uninstall == other.uninstall
            and self.uninstall_generation == other.uninstall_generation
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "ServiceAssignments { roles: ", len(self.roles), ", hosts: ", len(self.hosts), ", role_min_versions: ",
            len(self.role_min_versions), ", host_min_versions: ", len(self.host_min_versions), ", uninstall: ",
            len(self.uninstall), ", uninstall_generation: ", self.uninstall_generation, " }",
        )
