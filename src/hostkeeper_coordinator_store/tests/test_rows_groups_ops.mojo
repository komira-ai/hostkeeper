# =============================================================================
# test_rows_groups_ops.mojo -- the marks of each (host group, package) as rows, and back.
# =============================================================================
#
# Ports the operations cases of crates/hostkeeper-coordinator/src/store/postgres/groups_tests.rs:
# `the_marks_round_trip_through_their_rows` and `a_marks_row_this_build_cannot_read_is_refused_naming_its_table_and_key`.
# (The desired state's cases of that file belong to the desired state's rows.)
#
# Differences from the Rust tests: a refusal is compared with the text `String(OpsError)` gives, and the rows of a table
# are compared as the values they hold (a JSON cell by its compact text).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.groups_marks import GroupMarks, GroupsMarks
from hostkeeper_coordinator_store.errors import OpsError, StoreError
from hostkeeper_coordinator_store.rows import KeyVal, Rows, Tables, Val, rows_in
from hostkeeper_coordinator_store.rows_groups_ops import (
    MIN_VERSIONS,
    ROLLOUT_DONE,
    ROLLOUTS,
    SERVICES,
    insert_marks,
    marks_of,
)


def _hex(pair: String) -> String:
    var out = String()
    for _ in range(32):
        out += pair
    return out^


def _every_mark_text() -> String:
    return (
        '{"min_version":"2.0.0","last_good":"2.3.0","halt":{"node_id":"web-01","check":"health","target":"2.4.0",'
        '"origin":"operator"},"halt_acked":[{"node_id":"web-02","target":"2.4.0"}],'
        '"halt_seen":[{"node_id":"web-03","target":"2.4.0"}],"halt_generation":2,'
        '"force":{"version":"2.3.1","generation":1,"reason":"fix forward","by":"alice","digest":"' + _hex("ab")
        + '","halt_generation":2,"targets":{"hosts":["web-01","web-02"]},"include_held":true,"hosts":["web-01"]},'
        '"force_generation":1,"rollout":{"version":"2.4.0","entered":2,"done":["web-01"],'
        '"paused":{"by":"alice","reason":"looking"}}}'
    )


def _marks() raises -> GroupsMarks:
    """`web` with the package `tierstore` (every mark) and `hostkeeper` (the default), and `canary` with `hostkeeper`
    holding a last good version and a host done."""
    var text = (
        '{"web":{"tierstore":' + _every_mark_text() + ',"hostkeeper":{}},'
        '"canary":{"hostkeeper":{"last_good":"1.0","rollout":{"done":["c-1"]}}}}'
    )
    return GroupsMarks.from_json(parse_document(text))


def _mark_rows(marks: GroupsMarks) raises -> Tables:
    var tables = Tables()
    insert_marks(marks, tables)
    return tables^


def _key(a: String, b: String) -> List[KeyVal]:
    return [KeyVal.text(a), KeyVal.text(b)]


def _t(text: String) -> Val:
    return Val.text(text)


def test_the_marks_round_trip_through_their_rows() raises:
    """Proves: the marks of each (group, package) are written as rows of `group_min_versions`, `group_services` (the halt,
    its reports and the force as their JSON, a mark at its default `NULL` or 0), `group_rollouts` and
    `group_rollout_done`, a pair whose marks are all at their default having no row, and read back equal but for that
    pair; a plan recorded with done hosts alone has its row.

    Catches: a group's halt or plan position lost at a restart on the database, or a row stored for a pair that holds
    nothing."""
    var marks = _marks()
    var tables = _mark_rows(marks)
    var services = rows_in(tables, "group_services")
    assert_equal(len(services), 2)
    assert_true(services.key_at(0) == _key("canary", "hostkeeper"))
    assert_true(services.key_at(1) == _key("web", "tierstore"))
    var canary: List[Val] = [_t("1.0"), Val.integer(0), Val.integer(0), Val.null(), Val.null(), Val.null(), Val.null()]
    assert_true(services.get(_key("canary", "hostkeeper")).value().copy() == canary)
    var web = services.get(_key("web", "tierstore")).value().copy()
    var force = marks.groups.get("web").value().get("tierstore").value().force.value().copy()
    assert_true(web[3] == Val.json(force.to_json()))
    assert_equal(
        write_text(web[5].json_value), '[{"node_id":"web-02","target":"2.4.0"}]'
    )
    assert_equal(
        write_text(web[6].json_value), '[{"node_id":"web-03","target":"2.4.0"}]'
    )
    var back = marks_of(tables)
    assert_true(back.groups.get("web").value().get("tierstore").value().force.value() == force)
    var minimums = rows_in(tables, "group_min_versions")
    assert_equal(len(minimums), 1)
    assert_true(minimums.get(_key("web", "tierstore")).value().copy() == [_t("2.0.0")])
    var rollouts = rows_in(tables, "group_rollouts")
    assert_true(
        rollouts.get(_key("web", "tierstore")).value().copy()
        == [_t("2.4.0"), Val.integer(2), _t("alice"), _t("looking")]
    )
    assert_true(
        rollouts.get(_key("canary", "hostkeeper")).value().copy()
        == [Val.null(), Val.integer(0), Val.null(), Val.null()]
    )
    var done = rows_in(tables, "group_rollout_done")
    assert_equal(len(done), 2)
    assert_true(done.key_at(0) == [KeyVal.text("canary"), KeyVal.text("hostkeeper"), KeyVal.text("c-1")])
    assert_true(done.key_at(1) == [KeyVal.text("web"), KeyVal.text("tierstore"), KeyVal.text("web-01")])
    assert_true(back == marks.without_defaults())
    var none = _mark_rows(GroupsMarks())
    for table in [
        MIN_VERSIONS(),
        SERVICES(),
        ROLLOUTS(),
        ROLLOUT_DONE(),
    ]:
        assert_equal(len(rows_in(none, table.name)), 0)
    assert_true(marks_of(Tables()) == GroupsMarks())


def _refusal(table: String, row: List[String], values: List[Val]) raises -> String:
    var key = List[KeyVal]()
    for part in row:
        key.append(KeyVal.text(part))
    var rows = Rows()
    _ = rows.insert(key^, values.copy())
    var tables = Tables()
    _ = tables.insert(table, rows^)
    try:
        _ = marks_of(tables)
    except e:
        return String(e)
    return String("accepted")


def _why(table: String, row: String, why: String) -> String:
    return String("database:") + table + ": the row " + row + ": " + why


def test_a_counter_above_the_largest_the_database_keeps_is_refused_in_the_marks() raises:
    """Proves: a halt or force generation above `i64::MAX` in a group's marks is refused when the rows are made, naming
    the counter.

    Catches: a group's generation wrapped to a negative number in the database."""
    var want = "database:counter: 18446744073709551615 is above the largest counter the database keeps"
    for which in range(2):
        var marks = _marks()
        var packages = marks.groups.get("web").value().copy()
        var one = packages.get("tierstore").value().copy()
        if which == 0:
            one.halt_generation = UInt64.MAX
        else:
            one.force_generation = UInt64.MAX
        _ = packages.insert("tierstore", one^)
        _ = marks.groups.insert("web", packages^)
        var refused = False
        var scratch = Tables()
        try:
            insert_marks(marks, scratch)
        except e:
            refused = True
            assert_equal(String(e), want)
        assert_true(refused)


def test_a_marks_row_this_build_cannot_read_is_refused_naming_its_table_and_key() raises:
    """Proves: a row of the marks' tables this build cannot read is refused naming its table and key and what is wrong: a
    group key that is no group name, a minimum version that is empty or does not parse, a counter that is negative, a halt
    that does not parse, stages entered above `u32`, and a package key that is no package name; a pause half there reads
    as no pause.

    Catches: a load that guesses at a row it cannot read, or names no table and key."""
    var bad_version = String()
    try:
        _ = Version.parse("nope")
    except e:
        bad_version = String(e)
    assert_equal(
        _refusal("group_min_versions", ["Web", "kbf"], [_t("1.0")]),
        _why(
            "group_min_versions",
            "Web/kbf",
            "not a host group name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter",
        ),
    )
    assert_equal(
        _refusal("group_min_versions", ["web", "kbf"], [Val.null()]),
        _why("group_min_versions", "web/kbf", "the version is empty"),
    )
    assert_equal(
        _refusal("group_min_versions", ["web", "kbf"], [_t("nope")]),
        _why("group_min_versions", "web/kbf", bad_version),
    )
    assert_equal(
        _refusal("group_services", ["web", "kbf"], [Val.null(), Val.integer(-1), Val.integer(0)]),
        _why("group_services", "web/kbf", "a counter is negative"),
    )
    assert_equal(
        _refusal(
            "group_services",
            ["web", "kbf"],
            [Val.null(), Val.integer(0), Val.integer(0), Val.null(), Val.json(parse_document('{"node_id":1}'))],
        ),
        _why("group_services", "web/kbf", "invalid type: integer `1`, expected a string"),
    )
    assert_equal(
        _refusal(
            "group_services",
            ["web", "kbf"],
            [Val.null(), Val.integer(0), Val.integer(0), Val.json(parse_document("5"))],
        ),
        _why("group_services", "web/kbf", "invalid type: integer `5`, expected struct ForceRecord"),
    )
    assert_equal(
        _refusal(
            "group_services",
            ["web", "kbf"],
            [Val.null(), Val.integer(0), Val.integer(0), Val.null(), Val.null(), Val.json(parse_document("5"))],
        ),
        _why("group_services", "web/kbf", "invalid type: integer `5`, expected a sequence"),
    )
    assert_equal(
        _refusal("group_rollouts", ["web", "kbf"], [Val.null(), Val.integer(Int64(UInt32.MAX) + 1)]),
        _why("group_rollouts", "web/kbf", "the stages entered are too many"),
    )
    assert_equal(
        _refusal("group_rollout_done", ["Web", "kbf", "n1"], List[Val]()),
        _why(
            "group_rollout_done",
            "Web/kbf/n1",
            "not a host group name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter",
        ),
    )
    var bad_package = Rows()
    _ = bad_package.insert(_key("web", "a b"), [_t("1.0"), Val.integer(0), Val.integer(0)])
    var tables = Tables()
    _ = tables.insert("group_services", bad_package^)
    var refused = String()
    try:
        _ = marks_of(tables)
    except e:
        refused = String(e)
    assert_equal(refused, 'database:group_services: host group web: "a b" is not a package name')
    var half = Rows()
    _ = half.insert(_key("web", "kbf"), [Val.null(), Val.integer(1), _t("alice"), Val.null()])
    var halves = Tables()
    _ = halves.insert("group_rollouts", half^)
    var read = marks_of(halves)
    var one = read.groups.get("web").value().get("kbf").value().copy()
    assert_true(not one.rollout.paused)
    assert_equal(one.rollout.entered, 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
