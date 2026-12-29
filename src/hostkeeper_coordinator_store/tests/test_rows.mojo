# =============================================================================
# test_rows.mojo -- the rows of the store's tables in memory: the statements a table writes, the changes between two
# states, a change laid over memory, and the values and keys.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/rows_tests.rs:
# `a_table_writes_one_row_by_its_whole_key`, `changes_delete_in_reverse_order_then_write_in_order`,
# `a_change_is_laid_over_memory_except_where_memory_changed_since`,
# `values_and_keys_answer_for_their_own_type_only` and `every_value_encodes_for_the_column_type_it_is_written_to`.
#
# Differences from the Rust tests:
# - A statement's parameters are komira's `PgValue`s (type number and text), compared as `describe_param` writes them
#   (`20:2` is an `int8` of 2, `25:ann` a text, `NULL:25` a null text). The encoding test checks the type each kind of
#   value is bound as, not the bytes `ToSql` writes (komira encodes them when the statement runs; the server tests
#   of test_pg_rows.mojo write and read each kind).
# - The ordering of keys and the sorted rows have tests of their own (`Rows` is a sorted list here, a `BTreeMap` there).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from db_postgres.wire.pg_types import OID_BOOL, OID_BYTEA, OID_INT4, OID_INT8, OID_JSONB, OID_TEXT, OID_TEXT_ARRAY
from json import JsonValue

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.rows import (
    Col,
    KeyCol,
    KeyTy,
    KeyVal,
    Rows,
    Stmt,
    Table,
    Tables,
    Ty,
    Val,
    changes,
    compare_keys,
    describe_param,
    laid_over,
    rows_in,
)


def _people() -> Table:
    var keys = List[KeyCol]()
    keys.append(KeyCol("team", KeyTy.TEXT))
    keys.append(KeyCol("seat", KeyTy.INT))
    var values = List[Col]()
    values.append(Col("who", Ty.TEXT))
    values.append(Col("age", Ty.INT))
    return Table("people", keys^, values^)


def _teams() -> Table:
    var keys = List[KeyCol]()
    keys.append(KeyCol("team", KeyTy.TEXT))
    return Table("teams", keys^, List[Col]())


def _team(name: String) -> List[KeyVal]:
    var out = List[KeyVal]()
    out.append(KeyVal.text(name))
    return out^


def _person(team: String, seat: Int64) -> List[KeyVal]:
    var out = List[KeyVal]()
    out.append(KeyVal.text(team))
    out.append(KeyVal.integer(seat))
    return out^


def _values(name: String, age: Int64) -> List[Val]:
    var out = List[Val]()
    out.append(Val.text(name))
    out.append(Val.integer(age))
    return out^


def _described(statement: Stmt) -> String:
    """The parameters of `statement`, comma-joined."""
    var out = String()
    var items = statement.described()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


def _sql(statements: List[Stmt]) -> List[String]:
    var out = List[String]()
    for s in statements:
        out.append(s.sql.copy())
    return out^


def _tables() -> List[Table]:
    var out = List[Table]()
    out.append(_teams())
    out.append(_people())
    return out^


def _insert_team(mut rows: Rows, name: String):
    _ = rows.insert(_team(name), List[Val]())


def _insert_person(mut rows: Rows, team: String, seat: Int64, name: String, age: Int64):
    _ = rows.insert(_person(team, seat), _values(name, age))


# Proves: the statements a table makes are exactly the select of every column in key order, the upsert of one row over
# any row of its key (naming each value column in the update), the insert-or-ignore of a table with no value columns,
# and the delete of one key, with the key and the values as parameters in column order and each of its column's type.
# Catches: a statement that names a column out of order, updates the key, or deletes by part of the key.
def test_a_table_writes_one_row_by_its_whole_key() raises:
    var people = _people()
    assert_equal(people.select(), "SELECT team, seat, who, age FROM people ORDER BY team, seat")
    var upsert = people.upsert(_person("a", 2), _values("ann", 30))
    assert_equal(
        upsert.sql,
        "INSERT INTO people (team, seat, who, age) VALUES ($1, $2, $3, $4) ON CONFLICT (team, seat) DO UPDATE SET"
        " who = EXCLUDED.who, age = EXCLUDED.age",
    )
    assert_equal(_described(upsert), "25:a,20:2,25:ann,20:30")
    assert_equal(len(upsert.params), 4)
    var ignore = _teams().upsert(_team("a"), List[Val]())
    assert_equal(ignore.sql, "INSERT INTO teams (team) VALUES ($1) ON CONFLICT (team) DO NOTHING")
    var delete = people.delete(_person("a", 2))
    assert_equal(delete.sql, "DELETE FROM people WHERE team = $1 AND seat = $2")
    assert_equal(_described(delete), "25:a,20:2")


# Proves: a commit's statements delete every gone row of the tables in the reverse of their order first, and then write
# every new or changed row in their order; a row that did not change writes nothing, and a part with no rows in `before`
# or `after` is read as empty.
# Catches: a row deleted after the table that refers to it is still written, a unique value taken before the row that
# held it is deleted, and a rewrite of a row that did not change.
def test_changes_delete_in_reverse_order_then_write_in_order() raises:
    var before_teams = Rows()
    _insert_team(before_teams, "a")
    _insert_team(before_teams, "b")
    var before_people = Rows()
    _insert_person(before_people, "a", 1, "ann", 30)
    _insert_person(before_people, "a", 2, "bob", 40)
    _insert_person(before_people, "b", 1, "cy", 50)
    var before = Tables()
    _ = before.insert("teams", before_teams^)
    _ = before.insert("people", before_people^)

    var after_teams = Rows()
    _insert_team(after_teams, "a")
    _insert_team(after_teams, "c")
    var after_people = Rows()
    _insert_person(after_people, "a", 1, "ann", 31)
    _insert_person(after_people, "a", 2, "bob", 40)
    var after = Tables()
    _ = after.insert("teams", after_teams^)
    _ = after.insert("people", after_people^)

    var tables = _tables()
    var statements = changes(tables, before, after)
    assert_equal(len(statements), 4)
    var delete_people = "DELETE FROM people WHERE team = $1 AND seat = $2"
    var delete_teams = "DELETE FROM teams WHERE team = $1"
    var insert_teams = "INSERT INTO teams (team) VALUES ($1) ON CONFLICT (team) DO NOTHING"
    var insert_people = (
        "INSERT INTO people (team, seat, who, age) VALUES ($1, $2, $3, $4) ON CONFLICT (team, seat) DO UPDATE SET"
        " who = EXCLUDED.who, age = EXCLUDED.age"
    )
    assert_equal(statements[0].sql, delete_people)
    assert_equal(_described(statements[0]), "25:b,20:1")
    assert_equal(statements[1].sql, delete_teams)
    assert_equal(_described(statements[1]), "25:b")
    assert_equal(statements[2].sql, insert_teams)
    assert_equal(_described(statements[2]), "25:c")
    assert_equal(statements[3].sql, insert_people)
    assert_equal(_described(statements[3]), "25:a,20:1,25:ann,20:31")

    assert_equal(len(changes(tables, after, after)), 0)
    assert_equal(len(changes(tables, Tables(), after)), 4)
    var to_nothing = _sql(changes(tables, after, Tables()))
    assert_equal(len(to_nothing), 4)
    assert_equal(to_nothing[0], delete_people)
    assert_equal(to_nothing[1], delete_people)
    assert_equal(to_nothing[2], delete_teams)
    assert_equal(to_nothing[3], delete_teams)


def _memory_of(name: String, age: Int64) -> Tables:
    var rows = Rows()
    _insert_person(rows, "a", 1, name, age)
    var out = Tables()
    _ = out.insert("people", rows^)
    return out^


def _person_values(tables: Tables, key: List[KeyVal]) -> Optional[List[Val]]:
    return rows_in(tables, "people").get(key)


def _is_values(found: Optional[List[Val]], name: String, age: Int64) -> Bool:
    return Bool(found) and found.value() == _values(name, age)


# Proves: laying a change over memory gives a row the change made its new value, removes a row the change deleted, and
# leaves a row alone that memory changed since the change's `before`, whatever the change did to it; a table only memory
# has is kept; a table the change names in neither state is read as empty.
# Catches: a change that landed after its commit's outcome was lost overwriting what memory did since, or being left out
# of memory.
def test_a_change_is_laid_over_memory_except_where_memory_changed_since() raises:
    var key = _person("a", 1)
    var other = _person("a", 2)
    var third = _person("a", 3)
    var before_rows = Rows()
    _ = before_rows.insert(key.copy(), _values("ann", 30))
    _ = before_rows.insert(other.copy(), _values("bob", 40))
    _ = before_rows.insert(third.copy(), _values("dee", 20))
    var before = Tables()
    _ = before.insert("people", before_rows.copy())
    var after_rows = Rows()
    _ = after_rows.insert(key.copy(), _values("ann", 31))
    _ = after_rows.insert(third.copy(), _values("dee", 20))
    _insert_person(after_rows, "a", 4, "eve", 22)
    var after = Tables()
    _ = after.insert("people", after_rows^)

    # Memory is what the commit started from, but for the row of `third`.
    var memory = before.copy()
    var memory_rows = before_rows.copy()
    _ = memory_rows.insert(third.copy(), _values("dee", 21))
    _ = memory.insert("people", memory_rows^)
    var elsewhere = Rows()
    _insert_team(elsewhere, "z")
    _ = memory.insert("elsewhere", elsewhere^)

    var over = laid_over(memory, before, after)
    assert_true(_is_values(_person_values(over, key), "ann", 31), "a changed row is written")
    assert_false(Bool(_person_values(over, other)), "a deleted row is removed")
    assert_true(_is_values(_person_values(over, third), "dee", 21), "a row memory changed since keeps its value")
    assert_true(_is_values(_person_values(over, _person("a", 4)), "eve", 22), "a new row is added")
    assert_true(over.contains("elsewhere"))

    # Memory changed the deleted row: it stays; memory deleted the changed row: it stays gone.
    var moved = before.copy()
    var moved_rows = before_rows.copy()
    _ = moved_rows.insert(other.copy(), _values("bob", 41))
    _ = moved_rows.remove(key)
    _ = moved.insert("people", moved_rows^)
    var over_moved = laid_over(moved, before, after)
    assert_true(_is_values(_person_values(over_moved, other), "bob", 41))
    assert_false(Bool(_person_values(over_moved, key)))

    # A table the change did not have in `before` or in `after` is read as empty.
    var none = laid_over(Tables(), Tables(), after)
    assert_equal(len(rows_in(none, "people")), 3)
    var gone = laid_over(_memory_of("ann", 30), _memory_of("ann", 30), Tables())
    assert_true(gone.contains("people"))
    assert_equal(len(rows_in(gone, "people")), 0)


# Proves: the accessors of a value answer for their own type and none for any other, text and null convert as the
# callers expect, and a key value becomes the same value as a parameter.
# Catches: a value read as the wrong type, and a key written as another type than it was read.
def test_values_and_keys_answer_for_their_own_type_only() raises:
    assert_true(Val.text_or_null(Optional[String]("x")) == Val.text("x"))
    assert_true(Val.text_or_null(Optional[String]()) == Val.null())
    assert_equal(Val.integer(7).as_int().value(), 7)
    assert_false(Bool(Val.null().as_int()))
    assert_false(Bool(Val.small(7).as_int()))
    assert_equal(KeyVal.text("k").as_text().value(), "k")
    assert_false(Bool(KeyVal.integer(1).as_text()))
    assert_true(KeyVal.text("k").to_val() == Val.text("k"))
    assert_true(KeyVal.integer(5).to_val() == Val.integer(5))
    assert_equal(describe_param(KeyVal.text("k").param()), "25:k")
    assert_equal(describe_param(KeyVal.integer(5).param()), "20:5")


# Proves: every kind of value is bound as the type of the column it is written to (a text, an `int8`, an `int4` for a
# `smallint`, a bool, a `jsonb` of its compact text, `bytea`, a text array), and null is a null of the column's type.
# Catches: a value kind whose binding is missing, a null typed as another column, or a value stored as null.
def test_every_value_is_bound_as_the_column_type_it_is_written_to() raises:
    var texts = List[String]()
    texts.append("a")
    texts.append("b c")
    var bytes = List[UInt8]()
    bytes.append(65)
    bytes.append(66)
    var json = parse_document('{"a":[1,2]}')
    var cases = List[Val]()
    cases.append(Val.text("t"))
    cases.append(Val.integer(-1))
    cases.append(Val.small(7))
    cases.append(Val.boolean(True))
    cases.append(Val.boolean(False))
    cases.append(Val.json(json))
    cases.append(Val.bytes(bytes))
    cases.append(Val.texts(texts))
    var expected = List[String]()
    expected.append(String(OID_TEXT) + ":t")
    expected.append(String(OID_INT8) + ":-1")
    expected.append(String(OID_INT4) + ":7")
    expected.append(String(OID_BOOL) + ":true")
    expected.append(String(OID_BOOL) + ":false")
    expected.append(String(OID_JSONB) + ':{"a":[1,2]}')
    expected.append(String(OID_BYTEA) + ":AB")
    expected.append(String(OID_TEXT_ARRAY) + ':{a,"b c"}')
    for i in range(len(cases)):
        assert_false(cases[i].param(Ty.TEXT).is_null)
        assert_equal(describe_param(cases[i].param(Ty.TEXT)), expected[i])
    # A null takes the type of its column; a value ignores it.
    assert_equal(describe_param(Val.null().param(Ty.TEXT)), "NULL:" + String(OID_TEXT))
    assert_equal(describe_param(Val.null().param(Ty.INT)), "NULL:" + String(OID_INT8))
    assert_equal(describe_param(Val.null().param(Ty.BOOL)), "NULL:" + String(OID_BOOL))
    assert_equal(describe_param(Val.null().param(Ty.JSON)), "NULL:" + String(OID_JSONB))
    assert_equal(describe_param(Val.null().param(Ty.TEXTS)), "NULL:" + String(OID_TEXT_ARRAY))
    assert_equal(describe_param(Val.text("t").param(Ty.INT)), expected[0])


# Proves: a row written with a null value column is bound with that column's type, and a value past the table's columns
# is bound by its own kind.
# Catches: a null of the wrong type, which the server refuses for a bigint column.
def test_a_null_value_column_is_typed_by_its_column() raises:
    var keys = List[KeyCol]()
    keys.append(KeyCol("id", KeyTy.INT))
    var values = List[Col]()
    values.append(Col("flag", Ty.BOOL))
    values.append(Col("body", Ty.JSON))
    values.append(Col("names", Ty.TEXTS))
    values.append(Col("n", Ty.INT))
    var table = Table("things", keys^, values^)
    var key = List[KeyVal]()
    key.append(KeyVal.integer(9))
    var row = List[Val]()
    row.append(Val.null())
    row.append(Val.null())
    row.append(Val.null())
    row.append(Val.null())
    var statement = table.upsert(key, row)
    assert_equal(
        _described(statement),
        "20:9,NULL:" + String(OID_BOOL) + ",NULL:" + String(OID_JSONB) + ",NULL:" + String(OID_TEXT_ARRAY) + ",NULL:"
        + String(OID_INT8),
    )
    assert_equal(
        statement.sql,
        "INSERT INTO things (id, flag, body, names, n) VALUES ($1, $2, $3, $4, $5) ON CONFLICT (id) DO UPDATE SET"
        " flag = EXCLUDED.flag, body = EXCLUDED.body, names = EXCLUDED.names, n = EXCLUDED.n",
    )
    var small_row = List[Val]()
    small_row.append(Val.small(1))
    small_row.append(Val.null())
    small_row.append(Val.small(2))
    assert_equal(
        table.upsert(key, small_row).sql,
        "INSERT INTO things (id, flag, body, names, n) VALUES ($1, $2::int4, $3, $4::int4, $5) ON CONFLICT (id) DO UPDATE"
        " SET flag = EXCLUDED.flag, body = EXCLUDED.body, names = EXCLUDED.names, n = EXCLUDED.n",
    )
    var extra = table.upsert(key, List[Val]())
    assert_equal(len(extra.params), 1)
    var past = List[Val]()
    past.append(Val.null())
    past.append(Val.null())
    past.append(Val.null())
    past.append(Val.null())
    past.append(Val.null())
    assert_equal(describe_param(table.upsert(key, past).params[5]), "NULL:" + String(OID_TEXT))


# Proves: keys order as Rust's derived `Ord` does (every text before every integer, texts by their bytes, integers by
# value, a key before the keys it is a prefix of), and the rows come out in that order whatever the order they went in,
# a row written again replaces its values, and a removed row is gone.
# Catches: rows written in a different order than the database sorts them by, and a key found by the wrong comparison.
def test_rows_are_ordered_by_their_keys_as_rust_orders_them() raises:
    assert_true(KeyVal.text("Z").compare(KeyVal.text("a")) < 0)
    assert_true(KeyVal.text("a").compare(KeyVal.text("ab")) < 0)
    assert_true(KeyVal.text("ab").compare(KeyVal.text("a")) > 0)
    assert_equal(KeyVal.text("a").compare(KeyVal.text("a")), 0)
    assert_true(KeyVal.text("zzz").compare(KeyVal.integer(-5)) < 0)
    assert_true(KeyVal.integer(-5).compare(KeyVal.text("")) > 0)
    assert_true(KeyVal.integer(-5).compare(KeyVal.integer(3)) < 0)
    assert_true(KeyVal.integer(3).compare(KeyVal.integer(-5)) > 0)
    assert_equal(KeyVal.integer(3).compare(KeyVal.integer(3)), 0)
    assert_true(KeyVal.integer(3) == KeyVal.integer(3))
    assert_true(KeyVal.integer(3) != KeyVal.text("3"))
    assert_true(compare_keys(_team("a"), _person("a", 1)) < 0)
    assert_true(compare_keys(_person("a", 1), _team("a")) > 0)
    assert_equal(compare_keys(_person("a", 1), _person("a", 1)), 0)
    assert_true(compare_keys(_person("a", 9), _person("b", 1)) < 0)
    assert_true(compare_keys(_person("a", 9), _person("a", 10)) < 0)

    var rows = Rows()
    _insert_person(rows, "b", 1, "cy", 50)
    _insert_person(rows, "a", 10, "ann", 30)
    _insert_person(rows, "a", 2, "bob", 40)
    _insert_person(rows, "B", 7, "dee", 20)
    assert_equal(len(rows), 4)
    assert_true(rows.key_at(0) == _person("B", 7))
    assert_true(rows.key_at(1) == _person("a", 2))
    assert_true(rows.key_at(2) == _person("a", 10))
    assert_true(rows.key_at(3) == _person("b", 1))
    assert_true(rows.value_at(1) == _values("bob", 40))
    var old = rows.insert(_person("a", 2), _values("bob", 41))
    assert_true(old.value() == _values("bob", 40))
    assert_equal(len(rows), 4)
    assert_true(rows.get(_person("a", 2)).value() == _values("bob", 41))
    assert_true(rows.contains(_person("b", 1)))
    assert_equal(rows.find(_person("zz", 0)), -1)
    assert_false(rows.contains(_person("a", 3)))
    assert_false(Bool(rows.get(_person("a", 3))))
    assert_false(Bool(rows.remove(_person("a", 3))))
    var removed = rows.remove(_person("a", 10))
    assert_true(removed.value() == _values("ann", 30))
    assert_equal(len(rows), 3)
    assert_false(rows.contains(_person("a", 10)))
    var copy = rows.copy()
    assert_true(copy == rows)
    _ = copy.insert(_person("c", 1), _values("x", 1))
    assert_true(copy != rows)
    var changed = rows.copy()
    _ = changed.insert(_person("a", 2), _values("bob", 99))
    assert_true(changed != rows)


# Proves: values are equal when their kinds and their contents are, a smallint is not a bigint, and every kind writes
# as Rust's `{:?}` of the variant.
# Catches: two values of different kinds that hold the same number read as one row, and a diagnostic that hides a
# value.
def test_values_compare_by_kind_and_content_and_write_as_rust_does() raises:
    assert_true(Val.integer(1) != Val.small(1))
    assert_true(Val.integer(1) == Val.integer(1))
    assert_true(Val.integer(1) != Val.integer(2))
    assert_true(Val.text("a") != Val.text("b"))
    assert_true(Val.text("") != Val.null())
    assert_true(Val.null() == Val.null())
    assert_true(Val.boolean(True) != Val.boolean(False))
    assert_true(Val.boolean(True) == Val.boolean(True))
    var one = List[UInt8]()
    one.append(1)
    var two = List[UInt8]()
    two.append(2)
    assert_true(Val.bytes(one) == Val.bytes(one))
    assert_true(Val.bytes(one) != Val.bytes(two))
    var a = List[String]()
    a.append("a")
    var b = List[String]()
    b.append("b")
    assert_true(Val.texts(a) == Val.texts(a))
    assert_true(Val.texts(a) != Val.texts(b))
    assert_true(Val.json(parse_document("[1]")) == Val.json(parse_document("[1]")))
    assert_true(Val.json(parse_document("[1]")) != Val.json(parse_document("[2]")))
    assert_equal(String(Val.null()), "Null")
    assert_equal(String(Val.text('a"b')), 'Text("a\\"b")')
    assert_equal(String(Val.integer(-3)), "Int(-3)")
    assert_equal(String(Val.small(4)), "Small(4)")
    assert_equal(String(Val.boolean(True)), "Bool(true)")
    assert_equal(String(Val.boolean(False)), "Bool(false)")
    assert_equal(String(Val.json(parse_document('{"a":1}'))), 'Json({"a":1})')
    assert_equal(String(Val.bytes(one)), "Bytes(1 bytes)")
    assert_equal(String(Val.texts(a)), 'Texts(["a"])')
    assert_equal(String(KeyVal.text("k")), 'Text("k")')
    assert_equal(String(KeyVal.integer(5)), "Int(5)")
    assert_equal(String(Ty.TEXT), "Text")
    assert_equal(String(Ty.INT), "Int")
    assert_equal(String(Ty.BOOL), "Bool")
    assert_equal(String(Ty.JSON), "Json")
    assert_equal(String(Ty.TEXTS), "Texts")
    assert_equal(String(KeyTy.TEXT), "Text")
    assert_equal(String(KeyTy.INT), "Int")
    assert_true(KeyTy.TEXT != KeyTy.INT)
    assert_true(Ty.TEXT != Ty.INT)
    var statement = _people().delete(_person("a", 2))
    assert_equal(String(statement), 'DELETE FROM people WHERE team = $1 AND seat = $2 ["25:a", "20:2"]')


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
