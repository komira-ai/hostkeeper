# =============================================================================
# test_rows_groups.mojo -- the host groups and their marks as rows, without a database.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/store/postgres/groups_tests.rs, all of which need no server:
# the_groups_round_trip_through_their_rows_in_list_order, a_maintenance_table_round_trips_through_the_policy_row,
# a_maintenance_table_out_of_range_in_a_row_is_refused_at_load, group_rows_the_reader_refuses_are_refused_at_load,
# the_marks_round_trip_through_their_rows and a_marks_row_this_build_cannot_read_is_refused_naming_its_table_and_key
# (the rows of the desired state's half are in rows_groups.mojo, the marks' in rows_groups_ops.mojo), with the same
# assertions; then the refusals the Rust tests leave to the unit of one column (a column that is not JSON, a halt report
# list that is not a list or does not read, a group key that is not text, a force that does not read).
# Difference: a Rust `Val::Json` is compared as a `serde_json::Value`, here as the text of a value in key order.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import UpdateResult

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.errors import OpsError, StoreError
from hostkeeper_coordinator_store.force import ForceRecord, ForceTargets
from hostkeeper_coordinator_store.groups_marks import GroupMarks, GroupsMarks
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup, HostGroups
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_coordinator_store.policy_maintenance import LinuxScope, Maintenance, XcodeDefault
from hostkeeper_coordinator_store.registry import Digest, IndexRecord
from hostkeeper_coordinator_store.releases import canonical_json
from hostkeeper_coordinator_store.rollouts import Pause, Rollout
from hostkeeper_coordinator_store.rows import KeyVal, Rows, Tables, Val, rows_in
from hostkeeper_coordinator_store.rows_groups import GROUP_DESIRED, HOST_GROUPS, PACKAGES, groups_of, insert_groups
from hostkeeper_coordinator_store.rows_groups_ops import (
    MARKS_TABLES,
    MIN_VERSIONS,
    ROLLOUTS,
    ROLLOUT_DONE,
    SERVICES,
    insert_marks,
    marks_of,
)
from hostkeeper_coordinator_store.state_json import key_text

comptime MALFORMED = "database:host_groups: the desired state is malformed: "


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _key(*parts: String) -> List[KeyVal]:
    var out = List[KeyVal]()
    for i in range(len(parts)):
        out.append(KeyVal.text(parts[i]))
    return out^


def _list(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _json(text: String) raises -> Val:
    """A JSON column holding `text`, its members in key order."""
    return Val.json(canonical_json(parse_document(text)))


def _web() raises -> HostGroup:
    """A group of `tierstore` and `hostkeeper` at generation 3, with the default policy (`web()` of the Rust tests)."""
    var desired = OrderedMap[GroupDesired]()
    _ = desired.insert(
        "tierstore",
        GroupDesired(_v("2.4.0"), 2, Optional[String]("ci-run-7"), Optional[Version](_v("2.3.0"))),
    )
    return HostGroup(_list("tierstore", "hostkeeper"), Policy(), 3, "alice", 1800000000, desired^)


def _groups() raises -> HostGroups:
    """Two groups: `web`, two packages with a desired version, and `canary`, `hostkeeper` alone with a policy."""
    var desired = OrderedMap[GroupDesired]()
    _ = desired.insert("hostkeeper", GroupDesired(_v("1.0"), 1, Optional[String](), Optional[Version]()))
    var policy = Policy()
    policy.bake_beats = 3
    var canary = HostGroup(_list("hostkeeper"), policy^, 1, "alice", 1800000000, desired^)
    var groups = OrderedMap[HostGroup]()
    _ = groups.insert("web", _web())
    _ = groups.insert("canary", canary^)
    return HostGroups(groups^)


def _rows_of(groups: HostGroups) raises -> Tables:
    var tables = Tables()
    insert_groups(groups, tables)
    return tables^


def _with_value(tables: Tables, table: String, key: List[KeyVal], at: Int, value: Val) -> Tables:
    """`tables` with column `at` of the row `key` of `table` set to `value`."""
    var out = tables.copy()
    var rows = rows_in(out, table)
    var row = rows.get(key).value().copy()
    row[at] = value.copy()
    _ = rows.insert(key.copy(), row^)
    _ = out.insert(table, rows^)
    return out^


def _without_rows(tables: Tables, table: String, group: String) -> Tables:
    """`tables` without the rows of `table` that belong to `group` (the first key column)."""
    var out = tables.copy()
    var rows = rows_in(out, table)
    var kept = Rows()
    for i in range(len(rows)):
        if key_text(rows.key_at(i), 0) != group:
            _ = kept.insert(rows.key_at(i), rows.value_at(i))
    _ = out.insert(table, kept^)
    return out^


def _refused(tables: Tables) raises -> String:
    try:
        _ = groups_of(tables)
    except e:
        assert_true(e.kind == StoreError.INVALID)
        return String(e)
    return String("accepted")


# Proves the tables of the groups are the ones migration 0008 adds, each with its key and its columns in order.
# Catches a column a write or a read would put in the wrong place.
def test_the_groups_tables_name_their_columns_in_order() raises:
    assert_equal(HOST_GROUPS().all_names(), _list("name", "generation", "policy", "by_name", "at_unix"))
    assert_equal(PACKAGES().all_names(), _list("host_group", "service", "position"))
    assert_equal(
        GROUP_DESIRED().all_names(),
        _list("host_group", "service", "version", "generation", "write_id", "replaced_version"),
    )
    assert_equal(MIN_VERSIONS().all_names(), _list("host_group", "service", "version"))
    assert_equal(
        SERVICES().all_names(),
        _list(
            "host_group",
            "service",
            "last_good",
            "halt_generation",
            "force_generation",
            "force",
            "halt",
            "halt_acked",
            "halt_seen",
        ),
    )
    assert_equal(ROLLOUTS().all_names(), _list("host_group", "service", "version", "entered", "paused_by", "paused_reason"))
    assert_equal(ROLLOUT_DONE().all_names(), _list("host_group", "service", "node_id"))
    var names = List[String]()
    for t in MARKS_TABLES():
        names.append(t.name.copy())
    assert_equal(names, _list("group_min_versions", "group_services", "group_rollouts", "group_rollout_done"))


# Proves the groups are written as one row of `host_groups` each (generation, policy as the file's JSON, author, time), one
# row of `host_group_packages` per package with its position in the list, and one row of `group_desired` per desired
# version (an absent write id and replaced version `NULL`), and read back equal, the list in its order; no group, no row.
# Catches a package list read back in name order instead of the group's order (which is the order of installs), and a
# field a row drops.
def test_the_groups_round_trip_through_their_rows_in_list_order() raises:
    var tables = _rows_of(_groups())
    var canary = rows_in(tables, "host_groups").get(_key("canary")).value().copy()
    assert_true(canary == [Val.integer(1), _json('{"bake_beats":3}'), Val.text("alice"), Val.integer(1800000000)])
    var packages = rows_in(tables, "host_group_packages")
    assert_equal(len(packages), 3)
    assert_true(packages.key_at(0) == _key("canary", "hostkeeper") and packages.value_at(0) == [Val.integer(0)])
    assert_true(packages.key_at(1) == _key("web", "hostkeeper") and packages.value_at(1) == [Val.integer(1)])
    assert_true(packages.key_at(2) == _key("web", "tierstore") and packages.value_at(2) == [Val.integer(0)])
    var desired = rows_in(tables, "group_desired")
    assert_true(
        desired.get(_key("canary", "hostkeeper")).value()
        == [Val.text("1.0"), Val.integer(1), Val.null(), Val.null()]
    )
    var tierstore = desired.get(_key("web", "tierstore")).value().copy()
    assert_true(tierstore[2] == Val.text("ci-run-7") and tierstore[3] == Val.text("2.3.0"))
    assert_true(groups_of(tables) == _groups())
    var none = _rows_of(HostGroups())
    for name in _list("host_groups", "host_group_packages", "group_desired"):
        assert_equal(len(rows_in(none, name)), 0)
    assert_true(groups_of(none) == HostGroups())
    assert_true(groups_of(Tables()) == HostGroups())


# Proves a counter above `i64::MAX` in a group (its generation, its time, a desired version's generation) is refused at the
# write with the text that names the number.
# Catches a counter written wrapped to a negative number.
def test_a_group_counter_above_the_largest_the_database_keeps_is_refused() raises:
    var want = "database:counter: 18446744073709551615 is above the largest counter the database keeps"
    for which in range(3):
        var groups = _groups()
        var web = groups.groups.get("web").value().copy()
        if which == 0:
            web.generation = UInt64.MAX
        elif which == 1:
            web.at_unix = UInt64.MAX
        else:
            var one = web.desired.get("tierstore").value().copy()
            one.generation = UInt64.MAX
            _ = web.desired.insert("tierstore", one^)
        _ = groups.groups.insert("web", web^)
        var refused = String()
        var sink = Tables()
        try:
            insert_groups(groups, sink)
        except e:
            assert_true(e.kind == StoreError.IO)
            refused = String(e)
        assert_equal(refused, String(want))


# Proves a group whose policy holds a maintenance table is written with the table in the policy's JSON, only the keys away
# from their defaults, and read back equal; a policy JSON of the release before, with no `maintenance` key, loads with the
# default table.
# Catches a maintenance table the rows drop, or a group of the release before loaded with another table than the default.
def test_a_maintenance_table_round_trips_through_the_policy_row() raises:
    var held = _groups()
    var canary = held.groups.get("canary").value().copy()
    canary.policy.maintenance = Maintenance(2, XcodeDefault.of_version_text("26.1"), True, LinuxScope.ALL, 3, 0, 900, 1800)
    _ = held.groups.insert("canary", canary^)
    var tables = _rows_of(held)
    assert_true(
        rows_in(tables, "host_groups").get(_key("canary")).value()[1]
        == _json(
            '{"bake_beats":3,"maintenance":{"xcode_keep":2,"xcode_default":"26.1","macos_major":true,'
            '"linux_scope":"all","batch":3,"min_serving":0,"drain_deadline_secs":900,"return_secs":1800}}'
        )
    )
    assert_true(groups_of(tables) == held)
    var before = _with_value(_rows_of(_groups()), "host_groups", _key("canary"), 1, _json('{"bake_beats":3}'))
    var loaded = groups_of(before)
    assert_true(loaded.groups.get("canary").value().policy.maintenance == Maintenance())
    assert_true(loaded == _groups())


def _with_policy_row(policy: String) raises -> Tables:
    return _with_value(_rows_of(_groups()), "host_groups", _key("canary"), 1, _json(policy))


# Proves a row whose policy holds a maintenance key out of range is refused at load naming `database:host_groups`, the group
# and the key with its reason; a table that is not a table of this build's keys is refused too.
# Catches a load less strict than a start on the files, which would run a group whose maintenance a `Put` refuses.
def test_a_maintenance_table_out_of_range_in_a_row_is_refused_at_load() raises:
    assert_equal(
        _refused(_with_policy_row('{"maintenance":{"batch":0}}')),
        String(MALFORMED) + "host group canary: policy maintenance: batch is not 1 to 10000",
    )
    assert_true(_refused(_with_policy_row('{"maintenance":{"reboot":true}}')).startswith(MALFORMED))


# Proves rows the state file's reader would refuse are refused at load naming `database:host_groups` and the group: a group
# with no package row, packages or a desired version of a group with no row, a policy key out of range, a name that is no
# group name, and a generation of 0.
# Catches a load less strict than a start on the files, which would place hosts by a group a start on the files refuses.
def test_group_rows_the_reader_refuses_are_refused_at_load() raises:
    var good = _rows_of(_groups())
    var no_packages = good.copy()
    _ = no_packages.insert("host_group_packages", Rows())
    assert_equal(_refused(no_packages), String(MALFORMED) + "host group canary: lists 0 packages, not 1 to 64")
    var no_group = good.copy()
    var only_canary = Rows()
    var groups_rows = rows_in(no_group, "host_groups")
    _ = only_canary.insert(_key("canary"), groups_rows.get(_key("canary")).value().copy())
    _ = no_group.insert("host_groups", only_canary^)
    assert_equal(_refused(no_group), String(MALFORMED) + "the packages of web, a group not held")
    var no_canary = _without_rows(_without_rows(good, "host_groups", "canary"), "host_group_packages", "canary")
    assert_equal(_refused(no_canary), String(MALFORMED) + "a desired version of canary, a group not held")
    assert_equal(
        _refused(_with_value(good, "host_groups", _key("canary"), 1, _json('{"bake_beats":101}'))),
        String(MALFORMED) + "host group canary: policy bake_beats: is over 100",
    )
    assert_equal(
        _refused(_with_value(good, "host_groups", _key("canary"), 0, Val.integer(0))),
        String(MALFORMED) + "host group canary: the group has generation 0",
    )
    var web_only = HostGroups()
    _ = web_only.groups.insert("web", _web())
    var misnamed = _rows_of(web_only)
    for name in _list("host_groups", "host_group_packages", "group_desired"):
        var renamed = Rows()
        var rows = rows_in(misnamed, name)
        for i in range(len(rows)):
            var key = rows.key_at(i)
            key[0] = KeyVal.text("Web")
            _ = renamed.insert(key^, rows.value_at(i))
        _ = misnamed.insert(name, renamed^)
    assert_true(_refused(misnamed).startswith(String(MALFORMED) + "host_groups: not a host group name"))


# Proves a column of a group that is not what its table holds is carried to the reader as it is: a counter read as a
# number, text as a string, `NULL` as `null`, and a value of another kind as `null`, so the reader refuses the row with its
# own words.
# Catches a column dropped quietly, or one guessed at, rather than refused.
def test_a_group_column_of_another_kind_reaches_the_reader_as_it_is() raises:
    var good = _rows_of(_groups())
    assert_equal(
        _refused(_with_value(good, "host_groups", _key("canary"), 2, Val.integer(5))),
        String(MALFORMED) + "host_groups: invalid type: integer `5`, expected a string",
    )
    assert_equal(
        _refused(_with_value(good, "host_groups", _key("canary"), 2, Val.boolean(True))),
        String(MALFORMED) + "host_groups: invalid type: null, expected a string",
    )
    assert_equal(
        _refused(_with_value(good, "host_groups", _key("canary"), 3, Val.text("later"))),
        String(MALFORMED) + 'host_groups: invalid type: string "later", expected u64',
    )
    var short = good.copy()
    var rows = rows_in(short, "host_group_packages")
    _ = rows.insert(_key("canary", "hostkeeper"), List[Val]())
    _ = short.insert("host_group_packages", rows^)
    assert_true(groups_of(short) == _groups())


# =============================================================================
# The marks (the operations state's half).
# =============================================================================


def _hex(pair: String) -> String:
    var out = String()
    for _ in range(32):
        out += pair
    return out^


def _every_mark() raises -> GroupMarks:
    """The marks of a package in a group, every field set (`every_mark` of host_groups_tests.rs)."""
    var acked = List[HaltAck]()
    acked.append(HaltAck(String("web-02"), _v("2.4.0"), Optional[UpdateResult]()))
    var seen = List[HaltAck]()
    seen.append(HaltAck(String("web-03"), _v("2.4.0"), Optional[UpdateResult]()))
    var hosts = List[String]()
    hosts.append("web-01")
    hosts.append("web-02")
    var ordered = List[String]()
    ordered.append("web-01")
    var done = OrderedSet()
    _ = done.insert("web-01")
    return GroupMarks(
        Optional[Version](_v("2.0.0")),
        Optional[Version](_v("2.3.0")),
        Optional[Halt](
            Halt(String("web-01"), String("health"), _v("2.4.0"), Optional[UpdateResult](), HaltOrigin.OPERATOR)
        ),
        acked^,
        seen^,
        2,
        Optional[ForceRecord](
            ForceRecord(
                _v("2.3.1"),
                1,
                String("fix forward"),
                String("alice"),
                Digest.parse(_hex("ab")),
                Optional[IndexRecord](),
                2,
                ForceTargets.of_hosts(hosts^),
                True,
                ordered^,
            )
        ),
        1,
        Rollout(Optional[Version](_v("2.4.0")), 2, done^, Optional[Pause](Pause(String("alice"), String("looking")))),
    )


def _marks() raises -> GroupsMarks:
    var bare = GroupMarks()
    bare.last_good = Optional[Version](_v("1.0"))
    _ = bare.rollout.done.insert("c-1")
    var web = OrderedMap[GroupMarks]()
    _ = web.insert("tierstore", _every_mark())
    _ = web.insert("hostkeeper", GroupMarks())
    var canary = OrderedMap[GroupMarks]()
    _ = canary.insert("hostkeeper", bare^)
    var groups = OrderedMap[OrderedMap[GroupMarks]]()
    _ = groups.insert("web", web^)
    _ = groups.insert("canary", canary^)
    return GroupsMarks(groups^)


def _mark_rows(marks: GroupsMarks) raises -> Tables:
    var tables = Tables()
    insert_marks(marks, tables)
    return tables^


# Proves the marks of each (group, package) are written as rows of `group_min_versions`, `group_services` (the halt, its
# reports and the force as their JSON, a mark at its default `NULL` or 0), `group_rollouts` and `group_rollout_done`, a pair
# whose marks are all at their default having no row, and read back equal but for that pair; a plan recorded with done hosts
# alone has its row.
# Catches a group's halt or plan position lost at a restart on the database, or a row stored for a pair that holds nothing.
def test_the_marks_round_trip_through_their_rows() raises:
    var tables = _mark_rows(_marks())
    var services = rows_in(tables, "group_services")
    assert_equal(len(services), 2)
    assert_true(services.key_at(0) == _key("canary", "hostkeeper") and services.key_at(1) == _key("web", "tierstore"))
    assert_true(
        services.value_at(0)
        == [Val.text("1.0"), Val.integer(0), Val.integer(0), Val.null(), Val.null(), Val.null(), Val.null()]
    )
    var force = _every_mark().force.value().copy()
    var tierstore = services.value_at(1)
    assert_true(tierstore[3] == Val.json(canonical_json(force.to_json())))
    assert_true(tierstore[0] == Val.text("2.3.0") and tierstore[1] == Val.integer(2) and tierstore[2] == Val.integer(1))
    assert_true(tierstore[4] == _json('{"check":"health","node_id":"web-01","origin":"operator","target":"2.4.0"}'))
    var read = marks_of(tables)
    assert_true(read.groups.get("web").value().get("tierstore").value().force.value() == force)
    assert_true(tierstore[5] == _json('[{"node_id":"web-02","target":"2.4.0"}]'))
    assert_true(tierstore[6] == _json('[{"node_id":"web-03","target":"2.4.0"}]'))
    var minimums = rows_in(tables, "group_min_versions")
    assert_equal(len(minimums), 1)
    assert_true(minimums.key_at(0) == _key("web", "tierstore") and minimums.value_at(0) == [Val.text("2.0.0")])
    var rollouts = rows_in(tables, "group_rollouts")
    assert_true(
        rollouts.get(_key("web", "tierstore")).value()
        == [Val.text("2.4.0"), Val.integer(2), Val.text("alice"), Val.text("looking")]
    )
    assert_true(
        rollouts.get(_key("canary", "hostkeeper")).value() == [Val.null(), Val.integer(0), Val.null(), Val.null()]
    )
    var done = rows_in(tables, "group_rollout_done")
    assert_equal(len(done), 2)
    assert_true(done.key_at(0) == _key("canary", "hostkeeper", "c-1"))
    assert_true(done.key_at(1) == _key("web", "tierstore", "web-01"))
    assert_true(read == _marks().without_defaults())
    var none = _mark_rows(GroupsMarks())
    for t in MARKS_TABLES():
        assert_equal(len(rows_in(none, t.name)), 0)
    assert_true(marks_of(Tables()) == GroupsMarks())


# Proves a counter above `i64::MAX` in the marks (a halt generation, a force generation) is refused at the write with the
# text that names the number.
# Catches a counter written wrapped to a negative number.
def test_a_marks_counter_above_the_largest_the_database_keeps_is_refused() raises:
    var want = "database:counter: 18446744073709551615 is above the largest counter the database keeps"
    for which in range(2):
        var marks = _marks()
        var web = marks.groups.get("web").value().copy()
        var one = web.get("tierstore").value().copy()
        if which == 0:
            one.halt_generation = UInt64.MAX
        else:
            one.force_generation = UInt64.MAX
        _ = web.insert("tierstore", one^)
        _ = marks.groups.insert("web", web^)
        var refused = String()
        var sink = Tables()
        try:
            insert_marks(marks, sink)
        except e:
            assert_true(e.kind == StoreError.IO)
            refused = String(e)
        assert_equal(refused, String(want))


def _mark_refusal(table: String, row: List[String], values: List[Val]) raises -> String:
    var tables = Tables()
    var rows = Rows()
    var key = List[KeyVal]()
    for part in row:
        key.append(KeyVal.text(part))
    _ = rows.insert(key^, values.copy())
    _ = tables.insert(table, rows^)
    try:
        _ = marks_of(tables)
    except e:
        assert_true(e.kind == OpsError.INVALID)
        return String(e)
    return String("accepted")


def _why(table: String, row: String, why: String) -> String:
    return String("database:") + table + ": the row " + row + ": " + why


def _bad_version() -> String:
    try:
        _ = Version.parse("nope")
    except e:
        return String(e)
    return String("a version")


def _vals(*items: Val) -> List[Val]:
    var out = List[Val]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


# Proves a row of the marks' tables this build cannot read is refused naming its table and key and what is wrong: a group
# key that is no group name, a minimum version that is empty or does not parse, a counter that is negative, a halt that does
# not parse, stages entered above `u32`, and a package key that is no package name; a pause half there reads as no pause.
# Catches a load that guesses at a row it cannot read, or names no table and key.
def test_a_marks_row_this_build_cannot_read_is_refused_naming_its_table_and_key() raises:
    var no_marks = _vals(Val.null(), Val.integer(0), Val.integer(0))
    assert_equal(
        _mark_refusal("group_min_versions", _list("Web", "kbf"), _vals(Val.text("1.0"))),
        _why(
            "group_min_versions",
            "Web/kbf",
            "not a host group name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter",
        ),
    )
    assert_equal(
        _mark_refusal("group_min_versions", _list("web", "kbf"), _vals(Val.null())),
        _why("group_min_versions", "web/kbf", "the version is empty"),
    )
    assert_equal(
        _mark_refusal("group_min_versions", _list("web", "kbf"), _vals(Val.text("nope"))),
        _why("group_min_versions", "web/kbf", _bad_version()),
    )
    assert_equal(
        _mark_refusal("group_services", _list("web", "kbf"), _vals(Val.null(), Val.integer(-1), Val.integer(0))),
        _why("group_services", "web/kbf", "a counter is negative"),
    )
    var bad_halt = no_marks.copy()
    bad_halt.append(Val.null())
    bad_halt.append(Val.json(parse_document('{"node_id":1}')))
    assert_equal(
        _mark_refusal("group_services", _list("web", "kbf"), bad_halt),
        _why("group_services", "web/kbf", "invalid type: integer `1`, expected a string"),
    )
    assert_equal(
        _mark_refusal(
            "group_rollouts", _list("web", "kbf"), _vals(Val.null(), Val.integer(Int64(UInt32.MAX) + 1))
        ),
        _why("group_rollouts", "web/kbf", "the stages entered are too many"),
    )
    var bad_package = Tables()
    var rows = Rows()
    _ = rows.insert(_key("web", "a b"), _vals(Val.text("1.0"), Val.integer(0), Val.integer(0)))
    _ = bad_package.insert("group_services", rows^)
    var refused = String()
    try:
        _ = marks_of(bad_package)
    except e:
        refused = String(e)
    assert_equal(refused, 'database:group_services: host group web: "a b" is not a package name')
    var half = Tables()
    var half_rows = Rows()
    _ = half_rows.insert(_key("web", "kbf"), _vals(Val.null(), Val.integer(1), Val.text("alice"), Val.null()))
    _ = half.insert("group_rollouts", half_rows^)
    var read = marks_of(half)
    assert_true(not read.groups.get("web").value().get("kbf").value().rollout.paused)
    assert_equal(read.groups.get("web").value().get("kbf").value().rollout.entered, 1)


# Proves the other columns of the marks are refused where they are read: a column of another kind than the table holds, a
# force or a halt that does not read, a list of halt reports that is not a list or does not read, a rollout negative or at
# a version that does not parse, a done host whose key is not text and a group name that is no group name in a rollout.
# Catches a column dropped quietly rather than refused naming its table and key.
def test_the_columns_of_a_marks_row_are_each_read_by_their_kind() raises:
    var no_marks = _vals(Val.null(), Val.integer(0), Val.integer(0))
    var on = _list("web", "kbf")
    var with_force = no_marks.copy()
    with_force.append(Val.json(parse_document("5")))
    assert_true(
        _mark_refusal("group_services", on, with_force).startswith(
            "database:group_services: the row web/kbf: invalid type: integer `5`"
        )
    )
    var force_not_json = no_marks.copy()
    force_not_json.append(Val.integer(3))
    assert_equal(
        _mark_refusal("group_services", on, force_not_json),
        _why("group_services", "web/kbf", "a column is not JSON"),
    )
    var acks_not_list = no_marks.copy()
    acks_not_list.append(Val.null())
    acks_not_list.append(Val.null())
    acks_not_list.append(Val.json(parse_document('{"node_id":"a"}')))
    assert_equal(
        _mark_refusal("group_services", on, acks_not_list),
        _why("group_services", "web/kbf", "invalid type: map, expected a sequence"),
    )
    var acks_bad = no_marks.copy()
    acks_bad.append(Val.null())
    acks_bad.append(Val.null())
    acks_bad.append(Val.null())
    acks_bad.append(Val.json(parse_document('[{"node_id":"a"}]')))
    assert_equal(
        _mark_refusal("group_services", on, acks_bad),
        _why("group_services", "web/kbf", "missing field `target`"),
    )
    assert_equal(
        _mark_refusal("group_rollouts", on, _vals(Val.null(), Val.integer(-1))),
        _why("group_rollouts", "web/kbf", "a counter is negative"),
    )
    assert_equal(
        _mark_refusal("group_rollouts", on, _vals(Val.text("nope"), Val.integer(1))),
        _why("group_rollouts", "web/kbf", _bad_version()),
    )
    assert_equal(
        _mark_refusal("group_rollouts", _list("Web", "kbf"), _vals(Val.null(), Val.integer(1))),
        _why(
            "group_rollouts",
            "Web/kbf",
            "not a host group name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter",
        ),
    )
    var not_text = Tables()
    var rows = Rows()
    var key = _key("web", "kbf")
    key.append(KeyVal.integer(5))
    _ = rows.insert(key^, List[Val]())
    _ = not_text.insert("group_rollout_done", rows^)
    var refused = String()
    try:
        _ = marks_of(not_text)
    except e:
        refused = String(e)
    assert_equal(refused, _why("group_rollout_done", "web/kbf/5", "a key column is not text"))
    var done = Tables()
    var done_rows = Rows()
    var done_key = _key("web", "kbf")
    done_key.append(KeyVal.text("h1"))
    _ = done_rows.insert(done_key^, List[Val]())
    _ = done.insert("group_rollout_done", done_rows^)
    var read = marks_of(done)
    assert_true(read.groups.get("web").value().get("kbf").value().rollout.done.contains("h1"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
