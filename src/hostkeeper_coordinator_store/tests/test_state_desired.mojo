# =============================================================================
# test_state_desired.mojo -- the desired state and the verdicts as rows, without a database.
# =============================================================================
#
# Ports the desired and verdicts tests of crates/hostkeeper-coordinator/src/store/postgres/state_tests.rs:
# the_desired_state_round_trips_through_its_rows, desired_rows_the_reader_refuses_are_refused_at_load,
# the_verdicts_round_trip_through_their_rows, verdict_rows_the_reader_refuses_are_refused_at_load and the place half of
# the_names_the_tables_check_are_the_ones_written; and, of generations_tests.rs,
# the_rows_of_a_state_whose_generation_the_database_cannot_hold_are_refused, with the same assertions. The operations
# state's tests of state_tests.rs are not here (its rows are another module's).
# Added: the rows of a whole state (a write record, a release, a registry of repositories, a host group) cut and read
# back, and the exact values of the columns Rust cuts from the file's JSON.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.at import place
from hostkeeper_coordinator_store.desired import Desired, Held
from hostkeeper_coordinator_store.errors import StoreError, VerdictsError
from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup, HostGroups
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_coordinator_store.registry import Digest, Registry
from hostkeeper_coordinator_store.releases import Release, canonical_json
from hostkeeper_coordinator_store.repositories import Kept, Registry as RepositoryRegistry
from hostkeeper_coordinator_store.role_limits import RoleLimits
from hostkeeper_coordinator_store.rows import KeyVal, Rows, Table, Tables, Val, rows_in
from hostkeeper_coordinator_store.state_desired import (
    DESIRED_TABLES,
    VERDICTS_TABLES,
    desired_of,
    desired_rows,
    verdicts_of,
    verdicts_rows,
)
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld
from hostkeeper_coordinator_store.write_record import Replaced, WriteId, WriteRecord


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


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


def _desired_at(at: String, fill: String) raises -> Held:
    """The state of `kbf` at `at`, with the registry holding the package digest of that version (`desired_at`)."""
    var held = Held()
    var desired = Desired.parse('{"version":"' + at + '","min_up":{"storage":1,"frontend":0}}')
    var registry = Registry.read(parse_document('{"' + at + '":"' + _rep(fill, 64) + '"}'))
    held.insert("kbf", desired^, registry^)
    return held^


def _with_index() raises -> Held:
    var held = _desired_at("1.0", "a")
    var body = (
        '{"version":"2.0","min_up":{"storage":0,"frontend":0},"release_index":{"digest":"' + _rep("ab", 32)
        + '","packages":{"linux-x86_64":"' + _rep("cd", 32) + '","macos-arm64":"' + _rep("ef", 32) + '"}}}'
    )
    var registry = Registry()
    held.insert("indexed", Desired.parse(body), registry^)
    return held^


def _with_value(tables: Tables, table: String, key: List[KeyVal], at: Int, value: Val) -> Tables:
    var out = tables.copy()
    var rows = rows_in(out, table)
    var row = rows.get(key).value().copy()
    row[at] = value.copy()
    _ = rows.insert(key.copy(), row^)
    _ = out.insert(table, rows^)
    return out^


def _with_row(tables: Tables, table: String, key: List[KeyVal], values: List[Val]) -> Tables:
    var out = tables.copy()
    var rows = rows_in(out, table)
    _ = rows.insert(key.copy(), values.copy())
    _ = out.insert(table, rows^)
    return out^


def _desired_refusal(tables: Tables) raises -> String:
    try:
        _ = desired_of(tables)
    except e:
        assert_true(e.kind == StoreError.INVALID)
        return String(e)
    return String("accepted")


def _names(tables: List[Table]) -> List[String]:
    var out = List[String]()
    for t in tables:
        out.append(t.name.copy())
    return out^


# Proves the desired state's tables are the ones `0001`, `0003`, `0004`, `0007` and `0008` add, in the order a row a later
# table refers to comes first, and the verdicts' two tables, each with its key and columns in order.
# Catches a column a write or a read would put in the wrong place, and a table written before the one it refers to.
def test_the_tables_of_the_desired_state_and_the_verdicts_name_their_columns_in_order() raises:
    assert_equal(
        _names(DESIRED_TABLES()),
        _list(
            "desired",
            "desired_digests",
            "releases",
            "repositories",
            "repository_generation",
            "host_groups",
            "host_group_packages",
            "group_desired",
        ),
    )
    assert_equal(
        DESIRED_TABLES()[0].all_names(),
        _list(
            "service",
            "version",
            "max_updating",
            "min_up",
            "release_digest",
            "release_index",
            "generation",
            "write_id",
            "replaced_version",
            "replaced_min_up",
        ),
    )
    assert_equal(DESIRED_TABLES()[1].all_names(), _list("service", "version", "release"))
    assert_equal(_names(VERDICTS_TABLES()), _list("verdict_standing", "verdict_counted"))
    assert_equal(VERDICTS_TABLES()[0].all_names(), _list("service", "node_id", "report"))
    assert_equal(VERDICTS_TABLES()[1].all_names(), _list("service", "position", "node_id", "report"))


# Proves the desired state, with a package digest registry and with a release index, is written as the rows of `desired` and
# `desired_digests` and read back as the same state, and an empty state has no rows.
# Catches a digest, an index or a minimum a row loses, and a row kept for a state that holds nothing.
def test_the_desired_state_round_trips_through_its_rows() raises:
    var held = _with_index()
    var tables = desired_rows(held)
    assert_equal(len(rows_in(tables, "desired")), 2)
    assert_equal(len(rows_in(tables, "desired_digests")), 1)
    var indexed = rows_in(tables, "desired").get(_key("indexed")).value().copy()
    assert_true(indexed[4].kind == Val.JSON, "the index is a document")
    assert_true(indexed[3].kind == Val.NULL, "no digest beside an index")
    assert_true(desired_of(tables) == held)
    var none = desired_rows(Held())
    for t in DESIRED_TABLES():
        assert_equal(len(rows_in(none, t.name)), 0)
    assert_true(desired_of(none) == Held())


# Proves the columns are what the file's JSON holds, each document with its members in key order: the version as text, the
# limits as objects, `NULL` for the digest and the index a state has none of, the registry one row a version, and the
# record's four columns after them.
# Catches a column cut from the wrong member or written out of key order (the rows are compared whole).
def test_the_columns_are_cut_from_the_files_json_in_key_order() raises:
    var held = _with_index()
    var tables = desired_rows(held)
    var kbf = rows_in(tables, "desired").get(_key("kbf")).value().copy()
    assert_equal(len(kbf), 9)
    assert_true(kbf[0] == Val.text("1.0"))
    assert_true(kbf[1].kind == Val.JSON and kbf[2].kind == Val.JSON)
    assert_equal(write_text(kbf[2].json_value), write_text(canonical_json(Desired.parse('{"version":"1.0","min_up":{"storage":1,"frontend":0}}').to_json().get("min_up"))))
    assert_true(kbf[3].kind == Val.NULL and kbf[4].kind == Val.NULL)
    assert_true(kbf[5] == Val.integer(0) and kbf[6].kind == Val.NULL and kbf[7].kind == Val.NULL and kbf[8].kind == Val.NULL)
    var indexed = rows_in(tables, "desired").get(_key("indexed")).value().copy()
    assert_equal(
        write_text(indexed[4].json_value),
        '{"digest":"' + _rep("ab", 32) + '","packages":{"linux-x86_64":"' + _rep("cd", 32)
        + '","macos-arm64":"' + _rep("ef", 32) + '"}}',
    )
    var digests = rows_in(tables, "desired_digests")
    assert_true(digests.key_at(0) == _key("kbf", "1.0"))
    assert_true(digests.value_at(0) == [Val.json(JsonValue.from_string(_rep("a", 64)))])


# Proves a whole state (a write record with a replaced version and a write id, a release set with an index digest, a
# registry of repositories at a generation, a host group with its desired version) is cut into rows and read back as the
# same state, every part by its own table.
# Catches a part of the state the rows leave out, or read back into another part.
def test_a_state_with_every_part_round_trips_through_its_rows() raises:
    var held = _with_index()
    var replaced = Replaced(Version.parse("0.9"), RoleLimits())
    _ = held.records.insert(
        "kbf", WriteRecord(4, Optional[Replaced](replaced^), Optional[WriteId](WriteId.parse("ci-run-9")))
    )
    var targets = parse_document(
        '{"linux-x86_64":{"entries":[{"installer":"deb","locations":[{"store":"github","locator":"o/kbf/v1/kbf.deb"}]}]}}'
    )
    var book = OrderedMap[Release]()
    _ = book.insert("1.0", Release.new(targets, Optional[Digest](Digest.parse(_rep("9", 64)))))
    _ = held.releases.insert("kbf", book^)
    held.host_groups = _one_group()
    var tables = desired_rows(held)
    var kbf = rows_in(tables, "desired").get(_key("kbf")).value().copy()
    assert_true(kbf[5] == Val.integer(4) and kbf[6] == Val.text("ci-run-9") and kbf[7] == Val.text("0.9"))
    assert_true(kbf[8].kind == Val.JSON)
    assert_equal(len(rows_in(tables, "releases")), 1)
    assert_equal(len(rows_in(tables, "host_groups")), 1)
    assert_equal(len(rows_in(tables, "group_desired")), 1)
    assert_true(desired_of(tables) == held)


def _one_group() raises -> HostGroups:
    var desired = OrderedMap[GroupDesired]()
    _ = desired.insert("hostkeeper", GroupDesired(Version.parse("1.0"), 1, Optional[String](), Optional[Version]()))
    var groups = OrderedMap[HostGroup]()
    _ = groups.insert("web", HostGroup(_list("hostkeeper"), Policy(), 1, "alice", 1800000000, desired^))
    return HostGroups(groups^)


# Proves a commit's rows of a desired state whose record holds a generation above `i64::MAX` are refused whole, with the
# counter's text, before any row is written.
# Catches a state whose rows are cut without its record's columns when they cannot be written.
def test_the_rows_of_a_state_whose_generation_the_database_cannot_hold_are_refused() raises:
    var held = Held()
    held.insert("web", Desired.parse('{"version":"1.0","min_up":{}}'), Registry())
    _ = held.records.insert("web", WriteRecord(UInt64.max, Optional[Replaced](), Optional[WriteId]()))
    var refused = String()
    try:
        _ = desired_rows(held)
    except e:
        assert_true(e.kind == StoreError.IO)
        refused = String(e)
    assert_equal(refused, "database:counter: 18446744073709551615 is above the largest counter the database keeps")


# Proves rows the desired-state reader refuses (a version that does not parse, a digest row with no service row, a service
# with no version) are refused at load naming the table, and rows with a key that is not text, or values of another type
# than the column's, are passed over rather than guessed at.
# Catches a load that is less strict than a start on the file.
def test_desired_rows_the_reader_refuses_are_refused_at_load() raises:
    var held = _desired_at("1.0", "a")
    var good = desired_rows(held)
    var bad_version = _with_value(good, "desired", _key("kbf"), 0, Val.text("nope"))
    assert_true(_desired_refusal(bad_version).startswith("database:desired: "))

    var orphan = _with_row(good, "desired_digests", _key("ghost", "1.0"), [Val.json(parse_document('{"digest":"x"}'))])
    assert_true(_desired_refusal(orphan) != "accepted")
    var no_release = _with_row(good, "desired_digests", _key("kbf", "2.0"), List[Val]())
    assert_true(_desired_refusal(no_release) != "accepted")

    # A value of another type than the column's is left out, as the file leaves out a field it does not hold.
    var passed_over = _with_value(good, "desired", _key("kbf"), 3, Val.integer(5))
    assert_true(desired_of(passed_over) == held)
    # A key that is not text names no service the reader takes.
    var not_text = _with_row(good, "desired_digests", [KeyVal.integer(1), KeyVal.integer(2)], [Val.null()])
    assert_true(_desired_refusal(not_text) != "accepted")
    var int_key = _with_row(good, "desired", [KeyVal.integer(9)], List[Val]())
    assert_true(_desired_refusal(int_key) != "accepted")


# Proves a refusal of the desired state's rows is the store's `Invalid` with the table's place and the reader's own text:
# a service whose row has no version is refused as the file's reader refuses a state with none.
# Catches a refusal that names no table or hides the reader's words.
def test_a_refused_desired_row_carries_the_readers_words() raises:
    var good = desired_rows(_desired_at("1.0", "a"))
    var no_version = _with_value(good, "desired", _key("kbf"), 0, Val.null())
    assert_equal(
        _desired_refusal(no_version), "database:desired: the desired state is malformed: missing field `version`"
    )
    var bad_record = _with_value(good, "desired", _key("kbf"), 5, Val.integer(-1))
    assert_equal(
        _desired_refusal(bad_record),
        "database:desired: the desired state is malformed: the row kbf: a negative generation",
    )
    var bad_release = _with_row(
        good, "releases", _key("kbf", "1.0"), [Val.json(parse_document("5")), Val.null()]
    )
    assert_equal(
        _desired_refusal(bad_release), "database:releases: the desired state is malformed: the row kbf 1.0: no targets"
    )


def _report() -> String:
    return '{"target":"2.0","outcome":"failed","phase":"boot","reason":"x"}'


def _verdicts(text: String) raises -> VerdictsHeld:
    return VerdictsHeld.from_json(parse_document(text))


def _verdicts_refusal(tables: Tables) raises -> String:
    try:
        _ = verdicts_of(tables)
    except e:
        assert_true(e.kind == VerdictsError.INVALID)
        return String(e)
    return String("accepted")


# Proves the verdicts (a standing one, counted ones out of host order, a service with only one of the two) are written as
# rows and read back as the same verdicts, and no verdicts is no rows.
# Catches a verdict a row loses, and counted verdicts that come back reordered.
def test_the_verdicts_round_trip_through_their_rows() raises:
    var held = _verdicts(
        '{"services":{"kbf":{"standing":{"s1":' + _report() + '},"counted":[{"node_id":"s2","report":' + _report()
        + '},{"node_id":"s1","report":' + _report() + '}]},"only-standing":{"standing":{"s1":' + _report()
        + '}},"only-counted":{"counted":[{"node_id":"s3","report":' + _report() + "}]}}}"
    )
    var order = _verdicts(
        '{"services":{"kbf":{"standing":{"s1":{"target":"2.0","outcome":"failed","phase":"boot","reason":"a",'
        '"order_id":"update-1","order_try":1}},"counted":[{"node_id":"s2","report":{"target":"2.0","outcome":"failed",'
        '"phase":"boot","reason":"b","order_id":"update-1","order_try":1}},{"node_id":"s1","report":{"target":"2.0",'
        '"outcome":"failed","phase":"boot","reason":"a","order_id":"update-1","order_try":1}}]}}}'
    )
    assert_true(verdicts_of(verdicts_rows(order)) == order)
    var tables = verdicts_rows(held)
    assert_equal(len(rows_in(tables, "verdict_standing")), 2)
    assert_equal(len(rows_in(tables, "verdict_counted")), 3)
    var counted = rows_in(tables, "verdict_counted")
    assert_true(counted.key_at(0) == [KeyVal.text("kbf"), KeyVal.integer(0)])
    assert_true(counted.value_at(0)[0] == Val.text("s2") and counted.value_at(1)[0] == Val.text("s1"))
    assert_equal(
        write_text(counted.value_at(0)[1].json_value),
        '{"outcome":"failed","reason":"x","target":"2.0"}',
    )
    assert_true(counted.key_at(2) == [KeyVal.text("only-counted"), KeyVal.integer(0)])
    assert_true(verdicts_of(tables) == held)
    var none = verdicts_rows(VerdictsHeld())
    assert_true(len(rows_in(none, "verdict_standing")) == 0 and len(rows_in(none, "verdict_counted")) == 0)
    assert_true(verdicts_of(none) == VerdictsHeld())


# Proves verdict rows the reader refuses are refused at load with the file reader's text and the table's place, and rows
# with a key that is not text are passed over.
# Catches a load of verdicts less strict than a start on the file.
def test_verdict_rows_the_reader_refuses_are_refused_at_load() raises:
    var tables = Tables()
    var standing = Rows()
    _ = standing.insert(_key("kbf", "s1"), [Val.json(parse_document('{"x":1}'))])
    _ = tables.insert("verdict_standing", standing^)
    assert_true(_verdicts_refusal(tables).startswith("database:verdicts: "))
    var counted = Tables()
    var rows = Rows()
    _ = rows.insert([KeyVal.text("kbf"), KeyVal.integer(0)], [Val.null(), Val.null()])
    _ = counted.insert("verdict_counted", rows^)
    assert_true(_verdicts_refusal(counted) != "accepted")
    # A key that is not text names no host the reader takes.
    var not_text = Tables()
    var odd = Rows()
    _ = odd.insert([KeyVal.integer(1), KeyVal.integer(2)], [Val.null()])
    _ = not_text.insert("verdict_standing", odd^)
    assert_true(_verdicts_refusal(not_text) != "accepted")
    var short = Tables()
    var none = Rows()
    _ = none.insert([KeyVal.text("kbf"), KeyVal.integer(0)], List[Val]())
    _ = short.insert("verdict_counted", none^)
    assert_true(_verdicts_refusal(short) != "accepted")


# Proves the place an error names is the table as `database:<table>`.
# Catches a place the stores' errors would name differently.
def test_the_place_an_error_names_is_the_table() raises:
    assert_equal(place("holds"), "database:holds")


# Proves two JSON columns are equal whatever the order their members were read in, as two `serde_json::Value`s are (a
# `jsonb` column answers its members shorter names first), and are unequal when any value or name differs.
# Catches a row read back from the database looking changed against the row that was written, which a commit would write
# again.
def test_json_columns_are_equal_whatever_the_order_of_their_members() raises:
    var a = Val.json(parse_document('{"b":1,"a":{"d":[1,{"y":1,"x":2}],"c":2}}'))
    var b = Val.json(parse_document('{"a":{"c":2,"d":[1,{"x":2,"y":1}]},"b":1}'))
    assert_true(a == b)
    assert_false(a == Val.json(parse_document('{"a":{"c":2,"d":[1,{"x":2,"y":1}]},"b":2}')))
    assert_false(a == Val.json(parse_document('{"a":{"c":2,"d":[{"x":2,"y":1},1]},"b":1}')))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
