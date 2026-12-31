# =============================================================================
# rows_groups_ops.mojo -- the host groups' marks of the operations state as the rows of the tables migration 0008 adds.
# =============================================================================
#
# The port of the operations state's half of crates/hostkeeper-coordinator/src/store/postgres/groups.rs: the tables of
# each (group, package)'s marks, one row per (group, package) in each table that holds something of it:
# `group_min_versions`; `group_services`, its last good version, halt, halt reports and force, each with its generation,
# as `jsonb` by their serde code; `group_rollouts` and `group_rollout_done`, its plan position. A pair whose marks are all
# at their default has no row. `insert_marks` puts the rows of a `GroupsMarks` into `Tables`; `marks_of` reads every
# value again, a row that does not parse refused naming its table and key.
#
# The desired state's half of groups.rs (`host_groups`, `host_group_packages`, `group_desired`) is in rows_groups.mojo.
#
# Differences from the Rust code:
# - A table is a function (`MIN_VERSIONS()`), a `Table` holding lists not being a `comptime` value.
# - `At.json` answers the JSON of a column (see at.mojo): the value is read here with the type's own reader, and a refusal
#   is `at.no(<the reader's text>)`, as `map_err(|e| self.no(e))` is.
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import JsonError, read_array
from hostkeeper_coordinator_store.at import At, int_of, place
from hostkeeper_coordinator_store.errors import OpsError, StoreError
from hostkeeper_coordinator_store.force import ForceRecord
from hostkeeper_coordinator_store.groups_marks import GroupMarks, GroupsMarks
from hostkeeper_coordinator_store.halts import Halt, HaltAck, acks_to_json
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.releases import canonical_json
from hostkeeper_coordinator_store.rollouts import Pause
from hostkeeper_coordinator_store.rows import Col, KeyCol, KeyTy, KeyVal, Rows, Table, Tables, Ty, Val, rows_in


def MIN_VERSIONS() -> Table:
    """The table of each (group, package)'s minimum version."""
    return Table(
        "group_min_versions",
        [KeyCol("host_group", KeyTy.TEXT), KeyCol("service", KeyTy.TEXT)],
        [Col("version", Ty.TEXT)],
    )


def SERVICES() -> Table:
    """The table of each (group, package)'s marks."""
    return Table(
        "group_services",
        [KeyCol("host_group", KeyTy.TEXT), KeyCol("service", KeyTy.TEXT)],
        [
            Col("last_good", Ty.TEXT),
            Col("halt_generation", Ty.INT),
            Col("force_generation", Ty.INT),
            Col("force", Ty.JSON),
            Col("halt", Ty.JSON),
            Col("halt_acked", Ty.JSON),
            Col("halt_seen", Ty.JSON),
        ],
    )


def ROLLOUTS() -> Table:
    """The table of each (group, package)'s plan position."""
    return Table(
        "group_rollouts",
        [KeyCol("host_group", KeyTy.TEXT), KeyCol("service", KeyTy.TEXT)],
        [Col("version", Ty.TEXT), Col("entered", Ty.INT), Col("paused_by", Ty.TEXT), Col("paused_reason", Ty.TEXT)],
    )


def ROLLOUT_DONE() -> Table:
    """The table of the hosts each (group, package)'s plan recorded done."""
    return Table(
        "group_rollout_done",
        [KeyCol("host_group", KeyTy.TEXT), KeyCol("service", KeyTy.TEXT), KeyCol("node_id", KeyTy.TEXT)],
        List[Col](),
    )


def MARKS_TABLES() -> List[Table]:
    """The tables of the marks, in the order the operations state lists them (after its own)."""
    var out = List[Table]()
    out.append(MIN_VERSIONS())
    out.append(SERVICES())
    out.append(ROLLOUTS())
    out.append(ROLLOUT_DONE())
    return out^


def _key(group: String, package: String) -> List[KeyVal]:
    return [KeyVal.text(group), KeyVal.text(package)]


def _acks(acks: List[HaltAck]) -> Val:
    """The halt reports as `jsonb`, `NULL` for none."""
    if len(acks) == 0:
        return Val.null()
    return Val.json(canonical_json(acks_to_json(acks)))


def insert_marks(marks: GroupsMarks, mut tables: Tables) raises StoreError:
    """Puts the rows of `marks` into `tables`, under the tables' names.

    Raises `StoreError`'s `IO`: a counter is above `i64::MAX`, which the store refuses."""
    var minimums = Rows()
    var services = Rows()
    var rollouts = Rows()
    var done = Rows()
    for g in range(len(marks.groups)):
        var group = marks.groups.key_at(g)
        var packages = marks.groups.value_at(g)
        for p in range(len(packages)):
            var package = packages.key_at(p)
            var one = packages.value_at(p)
            if one.min_version:
                _ = minimums.insert(_key(group, package), [Val.text(one.min_version.value().as_str())])
            var last_good = Optional[String]()
            if one.last_good:
                last_good = Optional[String](one.last_good.value().as_str())
            var force = Val.null()
            if one.force:
                force = Val.json(canonical_json(one.force.value().to_json()))
            var halt = Val.null()
            if one.halt:
                halt = Val.json(canonical_json(one.halt.value().to_json()))
            var row = List[Val]()
            row.append(Val.text_or_null(last_good^))
            row.append(Val.integer(int_of(one.halt_generation)))
            row.append(Val.integer(int_of(one.force_generation)))
            row.append(force^)
            row.append(halt^)
            row.append(_acks(one.halt_acked))
            row.append(_acks(one.halt_seen))
            var stored = row[0].kind != Val.NULL or row[1] != Val.integer(0) or row[2] != Val.integer(0)
            for i in range(3, len(row)):
                if row[i].kind != Val.NULL:
                    stored = True
            if stored:
                _ = services.insert(_key(group, package), row^)
            if not one.rollout.is_empty():
                var version = Optional[String]()
                if one.rollout.version:
                    version = Optional[String](one.rollout.version.value().as_str())
                var by = Optional[String]()
                var reason = Optional[String]()
                if one.rollout.paused:
                    by = Optional[String](one.rollout.paused.value().by.copy())
                    reason = Optional[String](one.rollout.paused.value().reason.copy())
                var values = List[Val]()
                values.append(Val.text_or_null(version^))
                values.append(Val.integer(Int64(one.rollout.entered)))
                values.append(Val.text_or_null(by^))
                values.append(Val.text_or_null(reason^))
                _ = rollouts.insert(_key(group, package), values^)
                for n in range(len(one.rollout.done)):
                    var key = _key(group, package)
                    key.append(KeyVal.text(one.rollout.done.key_at(n)))
                    _ = done.insert(key^, List[Val]())
    _ = tables.insert(MIN_VERSIONS().name, minimums^)
    _ = tables.insert(SERVICES().name, services^)
    _ = tables.insert(ROLLOUTS().name, rollouts^)
    _ = tables.insert(ROLLOUT_DONE().name, done^)


struct _Place(Copyable, Movable):
    """The (group, package) of a row and the marks held for it so far."""

    var group: String
    var package: String
    var marks: GroupMarks

    def __init__(out self, var group: String, var package: String, var marks: GroupMarks):
        self.group = group^
        self.package = package^
        self.marks = marks^


def _entry(marks: GroupsMarks, at: At) raises OpsError -> _Place:
    """The marks of the (group, package) of the row `at`, at their default when none are held."""
    var name = at.key(0)
    var group: GroupName
    try:
        group = GroupName.parse(name)
    except e:
        raise at.no(String(e))
    var package = at.key(1)
    var held = marks.groups.get(group.as_str())
    if held:
        var one = held.value().get(package)
        if one:
            return _Place(group.as_str(), package^, one.take())
    return _Place(group.as_str(), package^, GroupMarks())


def _store(mut marks: GroupsMarks, var slot: _Place):
    """Puts the marks of `slot` back where they were taken from."""
    var packages = OrderedMap[GroupMarks]()
    var held = marks.groups.get(slot.group)
    if held:
        packages = held.take()
    _ = packages.insert(slot.package, slot.marks.copy())
    _ = marks.groups.insert(slot.group, packages^)


def _acks_at(at: At, i: Int) raises OpsError -> List[HaltAck]:
    """The halt reports of column `i`, none for `NULL`."""
    var out = List[HaltAck]()
    var found = at.json(i)
    if found:
        try:
            var items = read_array(found.take())
            for k in range(len(items)):
                out.append(HaltAck.from_json(items[k], False))
        except e:
            raise at.no(e.text)
    return out^


def marks_of(tables: Tables) raises OpsError -> GroupsMarks:
    """The marks `tables` hold: every value parsed again, a row that does not parse refused, naming its table and its
    key; a table they lack reads as empty.

    Raises `OpsError.INVALID`: a row holds what this build cannot read."""
    var marks = GroupsMarks()
    var minimums = rows_in(tables, MIN_VERSIONS().name)
    for r in range(len(minimums)):
        var at = At(MIN_VERSIONS().name, minimums.key_at(r), minimums.value_at(r))
        var version = at.version(0)
        if not version:
            raise at.no("the version is empty")
        var slot = _entry(marks, at)
        slot.marks.min_version = version^
        _store(marks, slot^)
    var services = rows_in(tables, SERVICES().name)
    for r in range(len(services)):
        var at = At(SERVICES().name, services.key_at(r), services.value_at(r))
        var slot = _entry(marks, at)
        slot.marks.last_good = at.version(0)
        slot.marks.halt_generation = at.count(1)
        slot.marks.force_generation = at.count(2)
        var force = at.json(3)
        slot.marks.force = Optional[ForceRecord]()
        if force:
            try:
                slot.marks.force = Optional[ForceRecord](ForceRecord.from_json(force.take(), False))
            except e:
                raise at.no(e.text)
        var halt = at.json(4)
        slot.marks.halt = Optional[Halt]()
        if halt:
            try:
                slot.marks.halt = Optional[Halt](Halt.from_json(halt.take(), False))
            except e:
                raise at.no(e.text)
        slot.marks.halt_acked = _acks_at(at, 5)
        slot.marks.halt_seen = _acks_at(at, 6)
        _store(marks, slot^)
    var rollouts = rows_in(tables, ROLLOUTS().name)
    for r in range(len(rollouts)):
        var at = At(ROLLOUTS().name, rollouts.key_at(r), rollouts.value_at(r))
        var counted = at.count(1)
        if counted > UInt64(4294967295):
            raise at.no("the stages entered are too many")
        var by = at.text(2)
        var reason = at.text(3)
        var paused = Optional[Pause]()
        if by and reason:
            paused = Optional[Pause](Pause(by.take(), reason.take()))
        var version = at.version(0)
        var slot = _entry(marks, at)
        slot.marks.rollout.version = version^
        slot.marks.rollout.entered = UInt32(counted)
        slot.marks.rollout.paused = paused^
        _store(marks, slot^)
    var done = rows_in(tables, ROLLOUT_DONE().name)
    for r in range(len(done)):
        var at = At(ROLLOUT_DONE().name, done.key_at(r), done.value_at(r))
        var node = at.key(2)
        var slot = _entry(marks, at)
        _ = slot.marks.rollout.done.insert(node)
        _store(marks, slot^)
    try:
        marks.check()
    except e:
        raise OpsError.invalid(place(SERVICES().name), e.text)
    return marks^
