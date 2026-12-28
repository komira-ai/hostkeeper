# =============================================================================
# test_state_ops.mojo -- the operations state as the rows of `0001`'s tables, and back.
# =============================================================================
#
# Ports the operations cases of crates/hostkeeper-coordinator/src/store/postgres/state_tests.rs:
# `an_operations_state_round_trips_through_its_rows`,
# `an_empty_operations_state_has_no_rows_and_a_half_pause_reads_unpaused`, `the_first_of_a_key_held_twice_stands`,
# `a_counter_above_the_largest_the_database_keeps_is_refused`,
# `a_row_this_build_cannot_read_is_refused_naming_its_table_and_key`,
# `a_report_that_does_not_parse_is_refused_at_load` and `the_names_the_tables_check_are_the_ones_written`.
#
# Differences from the Rust tests: the state `rich_ops` and `full_ops` build is read from the JSON of the ops file (a
# plan position is not in the file, so the rollouts are read from their own JSON); a refusal is compared with the text
# `String(OpsError)` gives; the audit line of `rich_ops` is not part of what the rows keep (`as_loaded` clears it). The
# messages of a report that serde cannot read are checked by their prefix, as the Rust test does.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.platform import Platform
from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.assignment import Entry
from hostkeeper_coordinator_store.errors import OpsError, StoreError
from hostkeeper_coordinator_store.groups_marks import GroupsMarks
from hostkeeper_coordinator_store.halts import HaltOrigin
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.maintenance_runs import sample_runs
from hostkeeper_coordinator_store.ops_state import Exclusion, HostOps, OpsState, ServiceOps
from hostkeeper_coordinator_store.rollouts import Rollout
from hostkeeper_coordinator_store.rows import KeyVal, Rows, Tables, Val, rows_in
from hostkeeper_coordinator_store.state_ops_of import ops_of
from hostkeeper_coordinator_store.state_ops_rows import (
    entry_name,
    hold_scope_name,
    hold_scope_target,
    ops_rows,
    ops_tables,
    origin_name,
    platform_name,
)
from hostkeeper_coordinator_store.at import int_of, place


def _hex(pair: String) -> String:
    var out = String()
    for _ in range(32):
        out += pair
    return out^


def _report(target: String, phase: String, reason: String) -> String:
    return (
        String('{"target":"') + target + '","outcome":"failed","phase":"' + phase + '","reason":"' + reason + '"}'
    )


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


def _rich_text() -> String:
    """An operations state with something in every list, out of order, entries at default (`rich_ops`), and the extras
    of `full_ops`, as the JSON of the ops file."""
    return (
        '{"schema":1,'
        '"hosts":{"s1":{"labels":{"rack":"r1","zone":"a"}},"s8":{}},'
        '"excluded":[{"service":"kbf","node_id":"s9","reason":"last in name, first in the list"},'
        '{"service":"kbf","node_id":"s2","reason":"bad disk"}],'
        '"services":{"kbf":{'
        '"halt":{"node_id":"s1","check":"disk_tainted","target":"2.0","origin":"updater"},'
        '"halt_acked":[{"node_id":"s3","target":"1.9"}],'
        '"halt_seen":[{"node_id":"s6","target":"2.0","report":' + _report("2.0", "halt", "late")
        + '},{"node_id":"s4","target":"2.0","report":' + _report("2.0", "halt", "early") + '}],'
        '"halt_generation":3,"last_good":"1.0","bad":["3.0","2.5"],'
        '"failure_acked":[{"node_id":"s5","report":' + _report("2.5", "boot", "x") + '}],'
        '"force_generation":2,"bad_by_force":["2.5"],"repository":"komira-next",'
        '"force":{"version":"2.0","generation":2,"reason":"now","by":"op","digest":"' + _hex("ab")
        + '","halt_generation":3,"targets":{"role":"storage"},"include_held":true,"hosts":["s1"]},'
        '"trusted_publishers":[{"repository":"acme/kbf","workflow":".github/workflows/release.yml",'
        '"ref":"refs/heads/main","environment":"prod","repository_id":"42",'
        '"called_workflows":["acme/hk/.github/workflows/set.yml@abc"],"host_groups":["lab"]}]},'
        '"idle":{},'
        '"only-repository":{"repository":"private"},'
        '"emptied":{"trusted_publishers":[]},'
        '"bare":{"last_good":"0.9","halt":{"node_id":"s1","check":"disk","target":"1.0","origin":"operator"}},'
        '"hooked":{"halt":{"node_id":"s1","check":"disk","target":"1.0"}},'
        '"reported":{"halt":{"node_id":"s1","check":"disk","target":"1.0","report":' + _report("1.0", "halt", "r")
        + '}}},'
        '"audit":[{"seq":7,"by":"operator","action":"exclude","service":"kbf","node_id":"s2","reason":"bad disk"}],'
        '"holds":[{"service":"kbf","scope":{"host":"s3"},"reason":"b","by":"op","at_unix":5},'
        '{"service":"kbf","scope":"fleet","reason":"a","by":"op","at_unix":4},'
        '{"service":"kbf","scope":{"role":"storage"},"reason":"role","by":"op","at_unix":3}],'
        '"assignments":{"kbf":{"roles":{"storage":"include"},"hosts":{"s4":"exclude"},'
        '"role_min_versions":{"storage":"1.0"},"host_min_versions":{"s9":"1.5"},"uninstall":{"s5":2},'
        '"uninstall_generation":4},"idle":{},'
        '"only-assigned":{"hosts":{"h1":"include"},"uninstall":{"h1":1},"uninstall_generation":1}},'
        '"inventory":[{"host_id":"s7","role":"storage","data_macs":["aa:bb:cc:dd:ee:01"],"serial":"SN7","by":"op",'
        '"at_unix":9,"approve_until_unix":1900000100,"used":{"request_id":"' + _hex("ab") + '","at_unix":1900000050}},'
        '{"host_id":"s0","by":"op","at_unix":8,"host_group":"web"}],'
        '"host_groups":{"web":{"tierstore":' + _every_mark_text() + '}}}'
    )


def _rollouts_text() -> String:
    return (
        '{"kbf":{"version":"2.0","entered":1,"done":["s1"],"paused":{"by":"op","reason":"look first"}},'
        '"idle":{},"web":{"version":"1.0","entered":2,"done":[]}}'
    )


def _full_ops() raises -> OpsState:
    """An operations state with something in every table, in every shape a field takes."""
    var state = OpsState.from_json(parse_document(_rich_text()), False)
    var rollouts = parse_document(_rollouts_text())
    for i in range(rollouts.num_members()):
        _ = state.rollouts.insert(rollouts.key_at(i), Rollout.from_json(rollouts.value_at(i), False))
    state.inventory[0].platform = Optional[Platform](Platform.LINUX_ARM64)
    state.inventory[1].platform = Optional[Platform](Platform.LINUX_X86_64)
    state.maintenance_runs = sample_runs()
    return state^


def _normal(state: OpsState) -> OpsState:
    """What a load keeps: the entries at their default (which the code reads as absent) left out."""
    var out = state.copy()
    out.hosts = out.hosts.copy()
    var hosts = state.hosts.copy()
    out.hosts = type_of(hosts)()
    for i in range(len(hosts)):
        if hosts.value_at(i) != HostOps():
            _ = out.hosts.insert(hosts.key_at(i), hosts.value_at(i))
    var services = state.services.copy()
    out.services = type_of(services)()
    for i in range(len(services)):
        if services.value_at(i) != ServiceOps():
            _ = out.services.insert(services.key_at(i), services.value_at(i))
    var assignments = state.assignments.copy()
    out.assignments = type_of(assignments)()
    for i in range(len(assignments)):
        if not assignments.value_at(i).is_empty():
            _ = out.assignments.insert(assignments.key_at(i), assignments.value_at(i))
    var rollouts = state.rollouts.copy()
    out.rollouts = type_of(rollouts)()
    for i in range(len(rollouts)):
        if not rollouts.value_at(i).is_empty():
            _ = out.rollouts.insert(rollouts.key_at(i), rollouts.value_at(i))
    out.host_groups = state.host_groups.without_defaults()
    return out^


def _as_loaded(state: OpsState) -> OpsState:
    """The operations state a load gives back for `state`: its ring left empty, entries at their default absent."""
    var out = _normal(state)
    out.audit = type_of(out.audit)()
    return out^


def _round(state: OpsState) raises -> OpsState:
    """The state read back from its rows, its default entries left out."""
    return _normal(ops_of(ops_rows(state)))


def _key(a: String) -> List[KeyVal]:
    return [KeyVal.text(a)]


def _key3(a: String, b: String, c: String) -> List[KeyVal]:
    return [KeyVal.text(a), KeyVal.text(b), KeyVal.text(c)]


def _t(text: String) -> Val:
    return Val.text(text)


def _all_text(value: Optional[ServiceOps]) -> Bool:
    return Bool(value)


def test_an_operations_state_round_trips_through_its_rows() raises:
    """Proves: an operations state with something in every table (every scope of a hold and of an assignment, a force, a
    halt and acknowledgements with and without their reports, a rollout paused and not, plans with and without hosts
    done, a service known only by its assignments) is written as rows and read back as the same state but for its ring,
    every table of the part is written, and an entry at its default is not stored.

    Catches: a field a table drops or garbles, a list that comes back out of order, and a default entry that is stored and
    read back as something else."""
    var state = _full_ops()
    var tables = ops_rows(state)
    var empty = List[String]()
    for table in ops_tables():
        if len(rows_in(tables, table.name)) == 0:
            empty.append(table.name.copy())
    assert_equal(len(empty), 0)
    var services = rows_in(tables, "services")
    var names = List[String]()
    for i in range(len(services)):
        names.append(services.key_at(i)[0].text_value.copy())
    assert_true(names == ["bare", "emptied", "kbf", "only-assigned", "only-repository"])
    assert_true(_round(state) == _as_loaded(state))
    var kbf = state.services.get("kbf").value().copy()
    assert_equal(len(kbf.bad), 2)


def test_an_empty_operations_state_has_no_rows_and_a_half_pause_reads_unpaused() raises:
    """Proves: an empty operations state has no rows and reads back empty, and a rollout whose pause has a name but no
    reason (or the reverse) reads back unpaused.

    Catches: a row made for nothing, and a half pause read as a pause."""
    var tables = ops_rows(OpsState())
    for table in ops_tables():
        assert_equal(len(rows_in(tables, table.name)), 0)
    assert_equal(len(tables), len(ops_tables()))
    assert_true(ops_of(Tables()) == OpsState())
    var half = Tables()
    var rows = Rows()
    _ = rows.insert(_key("web"), [Val.null(), Val.integer(1), _t("op"), Val.null()])
    _ = half.insert("rollouts", rows^)
    var state = ops_of(half)
    assert_true(not state.rollouts.get("web").value().paused)
    assert_equal(state.rollouts.get("web").value().entered, 1)
    var other = Tables()
    var rows2 = Rows()
    _ = rows2.insert(_key("web"), [Val.null(), Val.integer(1), Val.null(), _t("why")])
    _ = other.insert("rollouts", rows2^)
    assert_true(not ops_of(other).rollouts.get("web").value().paused)


def test_the_first_of_a_key_held_twice_stands() raises:
    """Proves: where the code holds one key twice (an exclusion, a hold) the first stands, as the first line of a file
    would, and a load reads one row for it.

    Catches: the later duplicate overwriting the first."""
    var state = OpsState()
    state.excluded = [
        Exclusion("kbf", "s2", "first"),
        Exclusion("kbf", "s2", "second"),
    ]
    state.holds = [
        HoldMark("kbf", HoldScope.fleet(), "first", "op", 1),
        HoldMark("kbf", HoldScope.fleet(), "second", "op", 1),
    ]
    var back = _round(state)
    assert_true(back.excluded == [Exclusion("kbf", "s2", "first")])
    assert_true(back.holds == [HoldMark("kbf", HoldScope.fleet(), "first", "op", 1)])


def _breaks(what: Int, mut state: OpsState):
    """Puts a counter above `i64::MAX` into `state`, in the place `what` names."""
    var big = UInt64.MAX
    if what == 0:
        var marks = state.services.get("kbf").value().copy()
        marks.halt_generation = big
        _ = state.services.insert("kbf", marks^)
    elif what == 1:
        var marks = state.services.get("kbf").value().copy()
        marks.force_generation = big
        _ = state.services.insert("kbf", marks^)
    elif what == 2:
        var assigned = state.assignments.get("kbf").value().copy()
        assigned.uninstall_generation = big
        _ = state.assignments.insert("kbf", assigned^)
    elif what == 3:
        var assigned = state.assignments.get("kbf").value().copy()
        _ = assigned.uninstall.insert("s5", big)
        _ = state.assignments.insert("kbf", assigned^)
    elif what == 4:
        state.holds[0].at_unix = big
    elif what == 5:
        state.inventory[0].at_unix = big
    elif what == 6:
        state.inventory[0].approve_until_unix = big
    else:
        state.inventory[0].used.value().at_unix = big


def test_a_counter_above_the_largest_the_database_keeps_is_refused() raises:
    """Proves: a counter above `i64::MAX` is refused at the write with the text that names the number, wherever the state
    holds one (a generation, a hold's time, an inventory time, an approval time, an inventory record's use, an uninstall
    generation), and the largest is written.

    Catches: a counter written wrapped to a negative number."""
    var want = "database:counter: 18446744073709551615 is above the largest counter the database keeps"
    assert_equal(int_of(UInt64(Int64.MAX)), Int64.MAX)
    var direct = False
    try:
        _ = int_of(UInt64.MAX)
    except e:
        direct = True
        assert_equal(String(e), want)
    assert_true(direct)
    for what in range(8):
        var state = _full_ops()
        _breaks(what, state)
        var refused = False
        try:
            _ = ops_rows(state)
        except e:
            refused = True
            assert_equal(String(e), want)
        assert_true(refused)


def _is_number(text: String) -> Bool:
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return False
    for b in bytes:
        if b < 48 or b > 57:
            return False
    return True


def _refusal(table: String, row: List[String], values: List[Val]) raises -> String:
    """What reading the one row `row` of `table` says: the refusal's text, or `accepted`."""
    var key = List[KeyVal]()
    for part in row:
        if _is_number(part):
            key.append(KeyVal.integer(Int64(atol(part))))
        else:
            key.append(KeyVal.text(part))
    var rows = Rows()
    _ = rows.insert(key^, values.copy())
    var tables = Tables()
    _ = tables.insert(table, rows^)
    try:
        _ = ops_of(tables)
    except e:
        return String(e)
    return String("accepted")


def _why(table: String, row: String, why: String) -> String:
    return String("database:") + table + ": the row " + row + ": " + why


def _bad_version() raises -> String:
    try:
        _ = Version.parse("nope")
    except e:
        return String(e)
    return String()


def _inventory(macs: Val, request: Val, used_at: Val, platform: String) -> List[Val]:
    return [
        _t("r"),
        macs.copy(),
        _t("b"),
        _t("s"),
        _t("n"),
        _t("op"),
        Val.integer(1),
        Val.integer(0),
        Val.integer(0),
        request.copy(),
        used_at.copy(),
        _t(platform),
    ]


def test_a_row_this_build_cannot_read_is_refused_naming_its_table_and_key() raises:
    """Proves: a row of the operations tables that this build cannot read is refused with a text that names its table and
    key and what is wrong (a key that is not text, a version that does not parse, a negative counter, a counter that is
    not a number, a value of the wrong type, a required value missing, a scope, entry, origin or kind it does not know, a
    list that is not a list, a report that is empty or does not parse, stages entered above `u32`).

    Catches: a load that guesses at a row it cannot read, or that names no table and key."""
    var bad_version = _bad_version()
    var zero = Val.integer(0)
    var null = Val.null()
    var text_row = _refusal("services", ["7"], List[Val]())
    assert_equal(text_row, _why("services", "7", "a key column is not text"))
    assert_equal(
        _refusal("services", ["kbf"], [_t("nope"), zero.copy(), zero.copy(), zero.copy(), null.copy()]),
        _why("services", "kbf", bad_version),
    )
    assert_equal(
        _refusal("services", ["kbf"], [Val.integer(1), zero.copy(), zero.copy(), zero.copy(), null.copy()]),
        _why("services", "kbf", "a column is not text"),
    )
    assert_equal(
        _refusal("services", ["kbf"], [null.copy(), Val.integer(-1), zero.copy(), zero.copy(), null.copy()]),
        _why("services", "kbf", "a counter is negative"),
    )
    assert_equal(
        _refusal("services", ["kbf"], [null.copy(), _t("1"), zero.copy(), zero.copy(), null.copy()]),
        _why("services", "kbf", "a counter is not a number"),
    )
    assert_equal(
        _refusal("services", ["kbf"], [null.copy(), zero.copy(), zero.copy(), zero.copy(), Val.integer(3)]),
        _why("services", "kbf", "a column is not JSON"),
    )
    var not_a_force = _refusal(
        "services", ["kbf"], [null.copy(), zero.copy(), zero.copy(), zero.copy(), Val.json(parse_document("5"))]
    )
    assert_true(
        not_a_force.startswith("database:services: the row kbf: invalid type: integer `5`"), not_a_force
    )
    var publishers = _refusal(
        "services",
        ["kbf"],
        [null.copy(), zero.copy(), zero.copy(), zero.copy(), null.copy(), null.copy(), Val.json(parse_document("5"))],
    )
    assert_true(publishers.startswith("database:services: the row kbf: invalid type: integer `5`"), publishers)
    assert_equal(
        _refusal("bad_versions", ["kbf", "nope"], [Val.boolean(False), zero.copy()]),
        _why("bad_versions", "kbf/nope", bad_version),
    )
    assert_equal(
        _refusal("bad_versions", ["kbf", "1.0"], [Val.boolean(False), null.copy()]),
        _why("bad_versions", "kbf/1.0", "a position is not a number"),
    )
    assert_equal(
        _refusal("failure_acks", ["kbf", "s1"], [null.copy(), zero.copy()]),
        _why("failure_acks", "kbf/s1", "the report is empty"),
    )
    var report = Val.json(parse_document(_report("2.0", "boot", "x")))
    assert_equal(
        _refusal("failure_acks", ["kbf", "s1"], [report.copy(), null.copy()]),
        _why("failure_acks", "kbf/s1", "a position is not a number"),
    )
    assert_equal(
        _refusal("host_labels", ["s1", "rack"], List[Val]()),
        _why("host_labels", "s1/rack", "a column that is required is empty"),
    )
    assert_equal(
        _refusal("exclusions", ["kbf", "s1"], [null.copy(), zero.copy()]),
        _why("exclusions", "kbf/s1", "a column that is required is empty"),
    )
    assert_equal(
        _refusal("exclusions", ["kbf", "s1"], [_t("r"), _t("0")]),
        _why("exclusions", "kbf/s1", "a position is not a number"),
    )
    assert_equal(
        _refusal("holds", ["kbf", "galaxy", "t"], [_t("r"), _t("b"), Val.integer(1), zero.copy()]),
        _why("holds", "kbf/galaxy/t", 'the scope "galaxy" is not one this build reads'),
    )
    assert_equal(
        _refusal("holds", ["kbf", "host", "t"], [_t("r"), _t("b"), Val.integer(-1), zero.copy()]),
        _why("holds", "kbf/host/t", "a counter is negative"),
    )
    assert_equal(
        _refusal("holds", ["kbf", "host", "t"], [_t("r"), _t("b"), Val.integer(1), null.copy()]),
        _why("holds", "kbf/host/t", "a position is not a number"),
    )
    assert_equal(
        _refusal("assignments", ["kbf", "role", "r"], [_t("maybe")]),
        _why("assignments", "kbf/role/r", 'the entry "maybe" is not one this build reads'),
    )
    assert_equal(
        _refusal("assignments", ["kbf", "galaxy", "r"], [_t("include")]),
        _why("assignments", "kbf/galaxy/r", 'the scope "galaxy" is not one this build reads'),
    )
    assert_equal(
        _refusal("min_versions", ["kbf", "role", "r"], [null.copy()]),
        _why("min_versions", "kbf/role/r", "the version is empty"),
    )
    assert_equal(
        _refusal("min_versions", ["kbf", "galaxy", "r"], [_t("1.0")]),
        _why("min_versions", "kbf/galaxy/r", 'the scope "galaxy" is not one this build reads'),
    )
    assert_equal(
        _refusal("uninstall_intents", ["kbf", "s1"], [Val.integer(-2)]),
        _why("uninstall_intents", "kbf/s1", "a counter is negative"),
    )
    var no_macs = Val.texts(List[String]())
    assert_equal(
        _refusal("inventory", ["h1"], _inventory(no_macs, _t("ab"), null, "")),
        _why("inventory", "h1", "a record's use is half there"),
    )
    assert_equal(
        _refusal("inventory", ["h1"], _inventory(no_macs, null, Val.integer(5), "")),
        _why("inventory", "h1", "a record's use is half there"),
    )
    assert_equal(
        _refusal("inventory", ["h1"], _inventory(no_macs, _t("ab"), Val.integer(-1), "")),
        _why("inventory", "h1", "a counter is negative"),
    )
    assert_equal(
        _refusal("inventory", ["h1"], _inventory(no_macs, null, null, "darwin-arm64")),
        _why("inventory", "h1", 'the platform "darwin-arm64" is not one a record states'),
    )
    assert_equal(
        _refusal("inventory", ["h1"], _inventory(_t("aa"), null, null, "")),
        _why("inventory", "h1", "the data MACs are not a list"),
    )
    assert_equal(
        _refusal("inventory", ["h1"], _inventory(null, null, null, "")),
        _why("inventory", "h1", "the data MACs are not a list"),
    )
    assert_equal(
        _refusal("halts", ["kbf"], [_t("s1"), _t("disk"), _t("2.0"), _t("alien"), null.copy()]),
        _why("halts", "kbf", 'the origin "alien" is not one this build reads'),
    )
    assert_equal(
        _refusal("halts", ["kbf"], [_t("s1"), _t("disk"), null.copy(), _t("hook"), null.copy()]),
        _why("halts", "kbf", "the target is empty"),
    )
    assert_equal(
        _refusal("halts", ["kbf"], List[Val]()),
        _why("halts", "kbf", "a column that is required is empty"),
    )
    assert_equal(
        _refusal("halt_reports", ["kbf", "weird", "s1"], [_t("2.0"), null.copy(), zero.copy()]),
        _why("halt_reports", "kbf/weird/s1", 'the kind "weird" is not one this build reads'),
    )
    assert_equal(
        _refusal("halt_reports", ["kbf", "seen", "s1"], [null.copy(), null.copy(), zero.copy()]),
        _why("halt_reports", "kbf/seen/s1", "the target is empty"),
    )
    assert_equal(
        _refusal("halt_reports", ["kbf", "seen", "s1"], [_t("2.0"), null.copy(), null.copy()]),
        _why("halt_reports", "kbf/seen/s1", "a position is not a number"),
    )
    assert_equal(
        _refusal("rollouts", ["web"], [null.copy(), Val.integer(Int64(UInt32.MAX) + 1), null.copy(), null.copy()]),
        _why("rollouts", "web", "the stages entered are too many"),
    )
    assert_equal(
        _refusal("rollouts", ["web"], [null.copy(), Val.integer(-1), null.copy(), null.copy()]),
        _why("rollouts", "web", "a counter is negative"),
    )
    assert_equal(
        _refusal("rollouts", ["web"], [_t("nope"), Val.integer(1), null.copy(), null.copy()]),
        _why("rollouts", "web", bad_version),
    )


def test_a_report_that_does_not_parse_is_refused_at_load() raises:
    """Proves: a bad version in a halt report, an unreadable report in a failure acknowledgement and a key of a table that
    is not text are each refused at load rather than read as empty; a halt, a halt report and a trusted-publisher list that
    do not parse are refused; and the largest `u32` of stages entered is read.

    Catches: a report that does not parse being dropped quietly."""
    var unreadable = _refusal("failure_acks", ["kbf", "s1"], [Val.json(parse_document('{"x":1}')), Val.integer(0)])
    assert_true(unreadable.startswith("database:failure_acks: the row kbf/s1: "), unreadable)
    var halt_report = _refusal(
        "halt_reports", ["kbf", "acked", "s1"], [_t("2.0"), Val.json(parse_document("[]")), Val.integer(0)]
    )
    assert_true(halt_report.startswith("database:halt_reports: the row kbf/acked/s1: "), halt_report)
    var halt = _refusal(
        "halts", ["kbf"], [_t("s1"), _t("disk"), _t("2.0"), _t("hook"), Val.json(parse_document("5"))]
    )
    assert_true(halt.startswith("database:halts: the row kbf: invalid type: integer `5`"), halt)
    var bytes = Rows()
    _ = bytes.insert([KeyVal.integer(3), KeyVal.text("k")], [_t("v")])
    var tables = Tables()
    _ = tables.insert("host_labels", bytes^)
    var refused = String()
    try:
        _ = ops_of(tables)
    except e:
        refused = String(e)
    assert_equal(refused, "database:host_labels: the row 3/k: a key column is not text")
    var largest = Rows()
    _ = largest.insert(_key("web"), [Val.null(), Val.integer(Int64(UInt32.MAX)), Val.null(), Val.null()])
    var rollouts = Tables()
    _ = rollouts.insert("rollouts", largest^)
    assert_equal(ops_of(rollouts).rollouts.get("web").value().entered, UInt32.MAX)


def test_the_lists_and_scopes_of_the_rows_read_back_each_as_what_was_written() raises:
    """Proves: the rows of a state read back with a service's bad versions and halt reports in their positions per kind, a
    halt of each origin, an assignment and a minimum of each scope, a hold of each scope, a label, an uninstall intent, a
    rollout with its done hosts, the platforms of the inventory, the maintenance runs and the groups' marks.

    Catches: a list read in key order instead of position order, and a scope or an origin read as another."""
    var state = _full_ops()
    var tables = ops_rows(state)
    var back = ops_of(tables)
    var kbf = back.services.get("kbf").value().copy()
    assert_equal(String(kbf.bad[0]), String(state.services.get("kbf").value().bad[0]))
    assert_equal(len(kbf.bad_by_force), 1)
    assert_equal(len(kbf.halt_seen), 2)
    assert_equal(kbf.halt_seen[0].node_id, "s6")
    assert_equal(kbf.halt_seen[1].node_id, "s4")
    assert_true(back.services.get("bare").value().halt.value().origin == HaltOrigin.OPERATOR)
    assert_true(back.services.get("hooked").value().halt.value().origin == HaltOrigin.HOOK)
    assert_true(back.services.get("kbf").value().halt.value().origin == HaltOrigin.UPDATER)
    assert_equal(len(back.holds), 3)
    assert_true(back.holds[2].scope == HoldScope.role("storage"))
    assert_equal(back.hosts.get("s1").value().labels.get("rack").value(), "r1")
    var assigned = back.assignments.get("kbf").value().copy()
    assert_true(assigned.roles.get("storage").value() == Entry.INCLUDE)
    assert_true(assigned.hosts.get("s4").value() == Entry.EXCLUDE)
    assert_equal(assigned.uninstall.get("s5").value(), 2)
    assert_equal(back.inventory[0].platform.value().as_str(), "linux-arm64")
    assert_equal(back.inventory[1].host_group, "web")
    assert_true(back.rollouts.get("kbf").value().done.contains("s1"))
    assert_true(back.maintenance_runs == state.maintenance_runs)
    assert_true(back.host_groups == state.host_groups.without_defaults())


def test_the_names_the_tables_check_are_the_ones_written() raises:
    """Proves: the table of each part is named as `0001`, `0008` and `0029` name it, in the order the rows are written, and
    a hold's scope, an assignment's entry and a halt's origin are spelt as the tables' checks allow.

    Catches: a spelling a table's CHECK refuses, and a table out of the order a row that refers to another needs."""
    assert_equal(place("holds"), "database:holds")
    assert_equal(hold_scope_name(HoldScope.host("h")), "host")
    assert_equal(hold_scope_target(HoldScope.host("h")), "h")
    assert_equal(hold_scope_name(HoldScope.role("r")), "role")
    assert_equal(hold_scope_target(HoldScope.role("r")), "r")
    assert_equal(hold_scope_name(HoldScope.fleet()), "fleet")
    assert_equal(hold_scope_target(HoldScope(HoldScope.FLEET, "ignored")), "")
    assert_equal(entry_name(Entry.INCLUDE), "include")
    assert_equal(entry_name(Entry.EXCLUDE), "exclude")
    assert_equal(origin_name(HaltOrigin.HOOK), "hook")
    assert_equal(origin_name(HaltOrigin.UPDATER), "updater")
    assert_equal(origin_name(HaltOrigin.OPERATOR), "operator")
    assert_equal(platform_name(Optional[Platform]()), "")
    assert_equal(platform_name(Optional[Platform](Platform.LINUX_ARM64)), "linux-arm64")
    assert_equal(platform_name(Optional[Platform](Platform.LINUX_X86_64)), "linux-x86_64")
    assert_equal(platform_name(Optional[Platform](Platform.MACOS_ARM64)), "darwin-arm64")
    var names = List[String]()
    for table in ops_tables():
        names.append(table.name.copy())
    assert_true(
        names
        == [
            "services",
            "bad_versions",
            "failure_acks",
            "host_labels",
            "exclusions",
            "holds",
            "assignments",
            "min_versions",
            "uninstall_intents",
            "inventory",
            "halts",
            "halt_reports",
            "rollouts",
            "rollout_done",
            "group_min_versions",
            "group_services",
            "group_rollouts",
            "group_rollout_done",
            "maintenance_runs",
            "maintenance_hosts",
        ]
    )
    var tables = ops_tables()
    assert_equal(
        tables[0].select(),
        "SELECT service, last_good, halt_generation, force_generation, uninstall_generation, force, repository,"
        " trusted_publishers FROM services ORDER BY service",
    )
    assert_equal(
        tables[9].select(),
        "SELECT host_id, role, data_macs, bmc_mac, serial, notes, by_name, at_unix, position, approve_until_unix,"
        " used_request_id, used_unix, platform, host_group FROM inventory ORDER BY host_id",
    )
    assert_equal(
        tables[10].select(),
        "SELECT service, node_id, check_name, target, origin, report FROM halts ORDER BY service",
    )
    assert_equal(
        tables[13].select(), "SELECT service, node_id FROM rollout_done ORDER BY service, node_id"
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
