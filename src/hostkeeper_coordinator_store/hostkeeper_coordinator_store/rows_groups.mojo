# =============================================================================
# rows_groups.mojo -- the host groups of the desired state as the rows of the tables migration 0008 adds, and back.
# =============================================================================
#
# The port of the desired state's half of crates/hostkeeper-coordinator/src/store/postgres/groups.rs
# (`docs/design/hostgroups.md`, section 8): `host_groups`, one row per group (its generation, its policy as the `jsonb`
# the state file holds, who changed it last and when), `host_group_packages`, one row per package of its list with its
# `position`, and `group_desired`, one row per desired version with its write record. `insert_groups` puts the rows of a
# `HostGroups` into `Tables`; `groups_of` puts each group's JSON together again from the rows and reads it with the
# state file's own reader, so a load is as strict as a start on the files.
#
# The operations state's half of groups.rs (the tables `group_min_versions`, `group_services`, `group_rollouts` and
# `group_rollout_done`, `insert_marks` and `marks_of`) is in rows_groups_ops.mojo.
#
# Differences from the Rust code:
# - A table is a function (`HOST_GROUPS()`), a `Table` holding lists not being a `comptime` value.
# - The policy column is the policy's JSON in key order, as `serde_json::to_value` makes it.
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import ObjectWriter
from hostkeeper_coordinator_store.at import int_of, place
from hostkeeper_coordinator_store.errors import DesiredError, StoreError
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.ordered import OrderedMap, key_less
from hostkeeper_coordinator_store.releases import canonical_json
from hostkeeper_coordinator_store.rows import Col, KeyCol, KeyTy, KeyVal, Rows, Table, Tables, Ty, Val, rows_in
from hostkeeper_coordinator_store.state_json import (
    Nested,
    json_array_of,
    json_of,
    json_or_null,
    key_at,
    key_text,
    value_at,
)


def HOST_GROUPS() -> Table:
    """The table of the groups."""
    return Table(
        "host_groups",
        [KeyCol("name", KeyTy.TEXT)],
        [Col("generation", Ty.INT), Col("policy", Ty.JSON), Col("by_name", Ty.TEXT), Col("at_unix", Ty.INT)],
    )


def PACKAGES() -> Table:
    """The table of each group's packages."""
    return Table(
        "host_group_packages",
        [KeyCol("host_group", KeyTy.TEXT), KeyCol("service", KeyTy.TEXT)],
        [Col("position", Ty.INT)],
    )


def GROUP_DESIRED() -> Table:
    """The table of each group's desired versions."""
    return Table(
        "group_desired",
        [KeyCol("host_group", KeyTy.TEXT), KeyCol("service", KeyTy.TEXT)],
        [Col("version", Ty.TEXT), Col("generation", Ty.INT), Col("write_id", Ty.TEXT), Col("replaced_version", Ty.TEXT)],
    )


def _text(s: String) -> KeyVal:
    return KeyVal.text(s)


def insert_groups(groups: HostGroups, mut tables: Tables) raises StoreError:
    """Puts the rows of `groups` into `tables`, under the tables' names.

    Raises `StoreError`'s `IO`: a counter is above `i64::MAX`, which the store refuses."""
    var rows = Rows()
    var packages = Rows()
    var desired = Rows()
    for g in range(len(groups.groups)):
        var name = groups.groups.key_at(g)
        var group = groups.groups.value_at(g)
        var row = List[Val]()
        row.append(Val.integer(int_of(group.generation)))
        row.append(Val.json(canonical_json(group.policy.to_json())))
        row.append(Val.text(group.by))
        row.append(Val.integer(int_of(group.at_unix)))
        _ = rows.insert([_text(name)], row^)
        for position in range(len(group.packages)):
            _ = packages.insert([_text(name), _text(group.packages[position])], [Val.integer(Int64(position))])
        for p in range(len(group.desired)):
            var one = group.desired.value_at(p)
            var values = List[Val]()
            values.append(Val.text(one.version.as_str()))
            values.append(Val.integer(int_of(one.generation)))
            values.append(Val.text_or_null(one.write_id.copy()))
            var replaced = Optional[String]()
            if one.replaced_version:
                replaced = Optional[String](one.replaced_version.value().as_str())
            values.append(Val.text_or_null(replaced^))
            _ = desired.insert([_text(name), _text(group.desired.key_at(p))], values^)
    _ = tables.insert(HOST_GROUPS().name, rows^)
    _ = tables.insert(PACKAGES().name, packages^)
    _ = tables.insert(GROUP_DESIRED().name, desired^)


def _refused(why: String) -> StoreError:
    """The refusal of the groups' rows: `database:host_groups: the desired state is malformed: <why>`."""
    return StoreError.invalid_state(place(HOST_GROUPS().name), DesiredError.malformed(why))


def value_json(value: Val) -> JsonValue:
    """A value as JSON: a counter as a number, else as `json_of` reads it (`NULL` as `null`)."""
    if value.kind == Val.INT:
        return JsonValue.from_i64(value.int_value)
    return json_or_null(json_of(value))


struct _Listed(Copyable, Movable):
    """The packages of one group as their rows hold them: each with its position."""

    var positions: List[Int64]
    var names: List[String]

    def __init__(out self):
        self.positions = List[Int64]()
        self.names = List[String]()

    def add(mut self, position: Int64, name: String):
        """Adds `name` at `position` in the order of `(position, name)`, as sorting a `Vec<(i64, String)>` orders it."""
        var at = len(self.names)
        for i in range(len(self.names)):
            if position < self.positions[i] or (position == self.positions[i] and key_less(name, self.names[i])):
                at = i
                break
        self.positions.insert(at, position)
        self.names.insert(at, name.copy())


def groups_of(tables: Tables) raises StoreError -> HostGroups:
    """The groups `tables` hold, read as the state file's reader reads them; a table they lack reads as empty.

    Raises `StoreError.INVALID`: a row holds what the reader refuses, the group named."""
    var groups = Nested()
    var host_groups = rows_in(tables, HOST_GROUPS().name)
    for r in range(len(host_groups)):
        var name = key_text(host_groups.key_at(r), 0)
        var values = host_groups.value_at(r)
        var fields = List[String]()
        fields.append("generation")
        fields.append("policy")
        fields.append("by")
        fields.append("at_unix")
        for i in range(min(len(fields), len(values))):
            groups.put(name, fields[i], value_json(values[i]))
        groups.put(name, "packages", JsonValue.empty_array())
    var lists = OrderedMap[Int]()
    var listed = List[_Listed]()
    var packages = rows_in(tables, PACKAGES().name)
    for r in range(len(packages)):
        var key = packages.key_at(r)
        var values = packages.value_at(r)
        var position = Int64(-1)
        if len(values) > 0:
            var found = values[0].as_int()
            if found:
                position = found.value()
        var group = key_text(key, 0)
        var at = lists.get(group)
        if not at:
            _ = lists.insert(group, len(listed))
            listed.append(_Listed())
            at = Optional[Int](len(listed) - 1)
        listed[at.value()].add(position, key_text(key, 1))
    for i in range(len(lists)):
        var name = lists.key_at(i)
        if not groups.contains(name):
            raise _refused(String("the packages of ") + name + ", a group not held")
        var names = List[JsonValue]()
        for j in range(len(listed[lists.value_at(i)].names)):
            names.append(JsonValue.from_string(listed[lists.value_at(i)].names[j].copy()))
        groups.put(name, "packages", json_array_of(names^))
    var desired = Nested()
    var group_desired = rows_in(tables, GROUP_DESIRED().name)
    for r in range(len(group_desired)):
        var key = group_desired.key_at(r)
        var values = group_desired.value_at(r)
        var name = key_text(key, 0)
        if not groups.contains(name):
            raise _refused(String("a desired version of ") + name + ", a group not held")
        var one = ObjectWriter(True)
        var fields = List[String]()
        fields.append("version")
        fields.append("generation")
        fields.append("write_id")
        fields.append("replaced_version")
        for i in range(min(len(fields), len(values))):
            if values[i].kind != Val.NULL:
                one.put(fields[i], value_json(values[i]))
        desired.put(name, key_text(key, 1), one^.build())
    var built = desired.build()
    for i in range(built.num_members()):
        groups.put(key_at(built, i), "desired", value_at(built, i))
    try:
        return HostGroups.read(groups.build())
    except e:
        raise _refused(String(e))
