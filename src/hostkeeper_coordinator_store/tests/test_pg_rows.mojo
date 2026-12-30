# =============================================================================
# test_pg_rows.mojo -- the statements of `rows.mojo` against a real server: every kind of value written to its column
# and read back, a null of each column's type, the delete of one key, and the refusal of a cell of another type.
# =============================================================================
#
# Not in the Rust tests of rows.rs (which encode each value for a column type without a server); the Rust tests of
# `tests/start.rs` that write and read a table of every column type are the model. It checks what the unit tests of
# test_rows.mojo cannot: that komira's binding of each `PgValue` is accepted by the column it is written to.
# One server serves the file; each test makes a database of its own.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from db_postgres.wire.pg_types import PgRows, PgValue

from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.rows import Col, KeyCol, KeyTy, KeyVal, Rows, Table, Ty, Val, null_at
from hostkeeper_coordinator_store.session import Dial, Session, StatementCount


def _session(server: TestServer, db: String) raises -> Session:
    """A database `db` of its own holding the schema and the table `things`, and a session on it."""
    server.create_database(db)
    server.execute(
        db,
        "CREATE SCHEMA hostkeeper; CREATE TABLE hostkeeper.things (team text NOT NULL, seat bigint NOT NULL, who text,"
        " flag boolean, body jsonb, names text[], n bigint, tiny smallint, PRIMARY KEY (team, seat))",
    )
    var dial = Dial.of(
        Dsn.parse(
            "host=127.0.0.1 port="
            + String(Int(server.port))
            + " user="
            + String(USER)
            + " password="
            + String(PASSWORD)
            + " dbname="
            + db
            + " sslmode=disable application_name="
            + db
        ),
        TIMEOUTS,
    )
    return dial.connect(StatementCount(), False)


def _things(with_tiny: Bool) -> Table:
    var keys = List[KeyCol]()
    keys.append(KeyCol("team", KeyTy.TEXT))
    keys.append(KeyCol("seat", KeyTy.INT))
    var values = List[Col]()
    values.append(Col("who", Ty.TEXT))
    values.append(Col("flag", Ty.BOOL))
    values.append(Col("body", Ty.JSON))
    values.append(Col("names", Ty.TEXTS))
    values.append(Col("n", Ty.INT))
    if with_tiny:
        values.append(Col("tiny", Ty.INT))
    return Table("things", keys^, values^)


def _key(team: String, seat: Int64) -> List[KeyVal]:
    var out = List[KeyVal]()
    out.append(KeyVal.text(team))
    out.append(KeyVal.integer(seat))
    return out^


def _full() raises -> List[Val]:
    var names = List[String]()
    names.append("x")
    names.append("y z")
    names.append("")
    var out = List[Val]()
    out.append(Val.text("ann"))
    out.append(Val.boolean(True))
    out.append(Val.json(parse_document('{"a":[1,2],"b":"c"}')))
    out.append(Val.texts(names))
    out.append(Val.integer(-7))
    return out^


def _nulls() -> List[Val]:
    var out = List[Val]()
    for _ in range(5):
        out.append(Val.null())
    return out^


def _read(mut session: Session, table: Table) raises -> Rows:
    var answer = session.query(table.select(), List[PgValue]())
    return table.rows_of(answer)


# Proves: a row of every kind of value, and a row of nothing but nulls, are written by `Table.upsert` and read back by
# `Table.rows_of` equal to what was written, in key order; a row written again changes its values; `Table.delete`
# removes one key and leaves the others; a `smallint` column takes a `Val.small`.
# Catches: a value kind the server refuses as bound, a null of the wrong type, a read that changes a value, and a delete
# that takes more than its key.
def test_every_kind_of_value_is_written_and_read_back(server: TestServer) raises:
    var session = _session(server, "pgr_all")
    var table = _things(False)
    var wide = _things(True)
    _ = session.execute(table.upsert(_key("b", 2), _nulls()).sql, table.upsert(_key("b", 2), _nulls()).params)
    var full = table.upsert(_key("a", 10), _full())
    _ = session.execute(full.sql, full.params)
    var read = _read(session, table)
    assert_equal(len(read), 2)
    assert_true(read.key_at(0) == _key("a", 10))
    assert_true(read.value_at(0) == _full())
    assert_true(read.key_at(1) == _key("b", 2))
    assert_true(read.value_at(1) == _nulls())

    var changed = _full()
    changed[0] = Val.text("bob")
    changed[4] = Val.null()
    var again = table.upsert(_key("a", 10), changed)
    _ = session.execute(again.sql, again.params)
    var read_again = _read(session, table)
    assert_equal(len(read_again), 2)
    assert_true(read_again.value_at(0) == changed)

    var tiny = _full()
    tiny.append(Val.small(12))
    var with_tiny = wide.upsert(_key("c", 3), tiny)
    _ = session.execute(with_tiny.sql, with_tiny.params)
    assert_equal(server.column("pgr_all", "SELECT tiny FROM hostkeeper.things WHERE team = 'c'")[0], "12")

    var delete = table.delete(_key("b", 2))
    assert_equal(session.execute(delete.sql, delete.params), UInt64(1))
    var read_deleted = _read(session, table)
    assert_equal(len(read_deleted), 2)
    assert_false(read_deleted.contains(_key("b", 2)))
    assert_true(read_deleted.contains(_key("a", 10)))
    assert_true(read_deleted.contains(_key("c", 3)))
    session.close()


def _refusal(mut session: Session, claimed: Ty) raises -> String:
    """What reading `who` (a text column) as `claimed` raises, or `read` when it does not."""
    var keys = List[KeyCol]()
    keys.append(KeyCol("team", KeyTy.TEXT))
    keys.append(KeyCol("seat", KeyTy.INT))
    var values = List[Col]()
    values.append(Col("who", claimed))
    var table = Table("things", keys^, values^)
    try:
        _ = _read(session, table)
    except e:
        return String(e)
    return String("read")


# Proves: a cell that is not the type the table names for it is refused with the store's words naming the row and the
# column (a text read as a bigint, a boolean, JSON or a list of texts), and a cell that is not there is refused.
# Catches: a load that reads a value of another type as something else.
def test_a_cell_of_another_type_is_refused(server: TestServer) raises:
    var session = _session(server, "pgr_bad")
    var row = List[Val]()
    row.append(Val.text("ab"))
    row.append(Val.null())
    row.append(Val.null())
    row.append(Val.null())
    row.append(Val.null())
    var statement = _things(False).upsert(_key("a", 1), row)
    _ = session.execute(statement.sql, statement.params)
    assert_equal(_refusal(session, Ty.TEXT), "read")
    assert_equal(_refusal(session, Ty.INT), "the database answered a cell that is not a bigint (row 0, column 2)")
    assert_equal(_refusal(session, Ty.BOOL), "the database answered a cell that is not a boolean (row 0, column 2)")
    assert_equal(_refusal(session, Ty.JSON), "the database answered a cell that is not JSON (row 0, column 2)")
    assert_equal(_refusal(session, Ty.TEXTS), "the database answered a cell that is not a list of texts (row 0, column 2)")
    var answer = session.query("SELECT team FROM things", List[PgValue]())
    assert_false(null_at(answer, 0, 0))
    var refused = False
    try:
        _ = null_at(answer, 5, 0)
    except e:
        refused = True
        assert_equal(String(e), "the database answered a cell that is not there (row 5, column 0)")
    assert_true(refused)
    session.close()


def main() raises:
    var server = TestServer.start()
    test_every_kind_of_value_is_written_and_read_back(server)
    test_a_cell_of_another_type_is_refused(server)
    server.stop()
