# =============================================================================
# test_sqlite_read_format.mojo -- what the reader of SQLite's file format reads from bytes: varints, the serial types of a
# record, the columns of a `CREATE TABLE` statement, the tables by name, and the text each type writes.
# =============================================================================
#
# New in the Mojo port. The Rust tests reach these functions through databases SQLite wrote and through files built page by page
# (test_sqlite_read.mojo and test_sqlite_read_pages.mojo port them); these tests hold each of them to its bytes and its text, so
# that every width of integer, the 9-byte varint, an ill-formed text, a name quoted three ways and the replacement of a table of
# the same name are read as the format says. Not ported: none (there is no Rust test of this file).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_health.sqlite_read_format import (
    Row,
    SqliteError,
    Table,
    Tables,
    Value,
    _columns,
    _record,
    _to_i64,
    _varint,
    ascii_lower,
    real_text,
    to_u64,
)
from hostkeeper_daemon_health.testing_ras import assert_strings, strings
from hostkeeper_daemon_health.testing_ras_pages import V, record, varint


def _bytes(*items: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(items)):
        out.append(UInt8(items[i]))
    return out^


def _one(serial: UInt64, body: List[UInt8]) -> List[V]:
    var out = List[V]()
    out.append(V.raw(serial, body))
    return out^


def _read_one(serial: UInt64, body: List[UInt8]) raises -> Value:
    """The only value of a record of one value of `serial` and `body`."""
    var values = _record(record(_one(serial, body)))
    assert_equal(len(values), 1)
    return values[0].copy()


def _error_of_one(serial: UInt64, body: List[UInt8]) raises -> SqliteError:
    """The error a record of one value of `serial` and `body` is refused with."""
    try:
        _ = _record(record(_one(serial, body)))
    except e:
        return e^
    raise Error("the record was read")


def _columns_of(sql: String) raises -> List[String]:
    var found = _columns(sql)
    if not found:
        raise Error("no columns: " + sql)
    return found.value().copy()


# Proves a varint of 1 to 9 bytes reads back as it was written, with where it ends: 0 and 127 in one byte, 128 and 16383 in two, the
# largest of eight bytes and the first of nine, and all 64 bits; one that runs off its bytes is an error by name. Catches a varint
# cut at eight bytes, its ninth byte taken for seven bits, or a read past the page.
def test_a_varint_reads_back_with_where_it_ends() raises:
    var values = List[UInt64]()
    values.append(0)
    values.append(127)
    values.append(128)
    values.append(16383)
    values.append(0x00FFFFFFFFFFFFFF)
    values.append(0x0100000000000000)
    values.append(UInt64.max)
    var widths = _bytes(1, 1, 2, 2, 8, 9, 9)
    for i in range(len(values)):
        var written = varint(values[i])
        assert_equal(len(written), Int(widths[i]))
        var read = _varint(written, 0)
        assert_equal(read.value, values[i])
        assert_equal(read.end, Int(widths[i]))
    var shifted = List[UInt8]()
    shifted.append(0)
    shifted.extend(Span(varint(300)))
    assert_equal(_varint(shifted, 1).value, UInt64(300))
    assert_equal(_varint(shifted, 1).end, 3)
    var cut = _bytes(0x80, 0x80, 0x80)
    var failed = SqliteError.not_sqlite()
    try:
        _ = _varint(cut, 0)
    except e:
        failed = e^
    assert_equal(failed, SqliteError.malformed("a varint past its page"))
    var nine = _bytes(0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80)
    failed = SqliteError.not_sqlite()
    try:
        _ = _varint(nine, 0)
    except e:
        failed = e^
    assert_equal(failed, SqliteError.malformed("a varint past its page"))


# Proves each serial type is read by its width and sign: the integers of 1, 2, 3, 4, 6 and 8 bytes, negative ones sign-extended, the
# constants 0 and 1 with no bytes, a real from its 8 bytes, a blob, a text, a text that is not UTF-8 lossily, an empty blob and text;
# a reserved type, and a body shorter than its type, are errors. Catches an integer of 3 or 6 bytes read unsigned, a real of the wrong
# byte order, an ill-formed text refused, or a short body read past its end.
def test_each_serial_type_is_read_by_its_width_and_sign() raises:
    assert_equal(_read_one(1, _bytes(0xFF)), Value.integer(-1))
    assert_equal(_read_one(1, _bytes(0x7F)), Value.integer(127))
    assert_equal(_read_one(2, _bytes(0x80, 0x00)), Value.integer(-32768))
    assert_equal(_read_one(3, _bytes(0x7F, 0xFF, 0xFF)), Value.integer(8388607))
    assert_equal(_read_one(3, _bytes(0xFF, 0x00, 0x00)), Value.integer(-65536))
    assert_equal(_read_one(4, _bytes(0x80, 0x00, 0x00, 0x00)), Value.integer(-2147483648))
    assert_equal(_read_one(5, _bytes(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE)), Value.integer(-2))
    assert_equal(_read_one(6, _bytes(0x80, 0, 0, 0, 0, 0, 0, 0)), Value.integer(Int64.min))
    assert_equal(_read_one(6, _bytes(0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF)), Value.integer(Int64.max))
    assert_equal(_read_one(7, _bytes(0x3F, 0xF8, 0, 0, 0, 0, 0, 0)), Value.real(1.5))
    assert_equal(_read_one(7, _bytes(0xC0, 0x04, 0, 0, 0, 0, 0, 0)), Value.real(-2.5))
    assert_equal(_read_one(8, _bytes()), Value.integer(0))
    assert_equal(_read_one(9, _bytes()), Value.integer(1))
    assert_equal(_read_one(12, _bytes()), Value.bytes(_bytes()))
    assert_equal(_read_one(13, _bytes()), Value.string(""))
    assert_equal(_read_one(16, _bytes(1, 2)), Value.bytes(_bytes(1, 2)))
    assert_equal(_read_one(19, _bytes(ord("a"), 0xFF, ord("b"))), Value.string("a" + chr(0xFFFD) + "b"))
    assert_equal(_error_of_one(10, _bytes()), SqliteError.malformed("a reserved serial type"))
    assert_equal(_error_of_one(11, _bytes()), SqliteError.malformed("a reserved serial type"))
    assert_equal(_error_of_one(7, _bytes(1, 2, 3, 4)), SqliteError.malformed("a field past its page"))
    assert_equal(_error_of_one(1, _bytes()), SqliteError.malformed("a field past its page"))
    assert_equal(_error_of_one(6, _bytes(1, 2, 3)), SqliteError.malformed("a field past its page"))
    var values = List[V]()
    values.append(V.integer(-7))
    values.append(V.text("ab"))
    values.append(V.raw(9, List[UInt8]()))
    var read = _record(record(values))
    assert_equal(len(read), 3)
    assert_equal(read[0], Value.integer(-7))
    assert_equal(read[1], Value.string("ab"))
    assert_equal(read[2], Value.integer(1))


# Proves the columns of a `CREATE TABLE` are its first words outside parentheses and quotes, lowercased and unquoted three ways,
# with the table constraints, an empty definition and a quoted empty name left out, a quote that is never closed taking the rest,
# and a statement with no parenthesized list, or its parentheses the wrong way round, none. Catches a constraint taken for a column,
# a list split inside a type's parentheses or a default's quotes, or a name left quoted.
def test_the_columns_of_a_create_statement_are_the_first_words_of_its_definitions() raises:
    assert_strings(
        _columns_of("CREATE TABLE t (a, B INT, `C` TEXT, \"d e\" REAL, [f g] BLOB)"), strings("a", "b", "c", "d e", "f g")
    )
    assert_strings(
        _columns_of(
            "CREATE TABLE t (a NUMERIC(10, 2), b TEXT DEFAULT 'x,y', Primary Key (a), UNIQUE (b), CHECK (a > 0), "
            + "CONSTRAINT k FOREIGN KEY (a) REFERENCES z (a), FOREIGN KEY (b) REFERENCES z (b))"
        ),
        strings("a", "b"),
    )
    assert_strings(_columns_of("CREATE TABLE t (a, , b, \"\", c)"), strings("a", "b", "c"))
    assert_strings(_columns_of('CREATE TABLE t (a, "ab)'), strings("a", "ab"))
    assert_strings(_columns_of("CREATE TABLE t ()"), List[String]())
    assert_strings(_columns_of("CREATE TABLE t (a, b (1, 2), c)"), strings("a", "b", "c"))
    assert_false(Bool(_columns("CREATE TABLE t")))
    assert_false(Bool(_columns("CREATE TABLE t )(")))
    assert_false(Bool(_columns("")))
    assert_equal(ascii_lower("MixedCase ÉA"), "mixedcase Éa")


# Proves the tables are kept in the order of their names and a table of a name already held is replaced, not added; a lookup of a
# name it lacks is none; a column is found by its name or is none. Catches tables out of order, the same name twice, or a lookup that
# finds the wrong table.
def test_the_tables_are_kept_in_the_order_of_their_names() raises:
    var tables = Tables()
    tables.insert(Table("m", 3, strings("a")))
    tables.insert(Table("b", 2, strings("x", "y")))
    tables.insert(Table("z", 4, strings("c")))
    tables.insert(Table("m", 9, strings("a", "d")))
    assert_strings(tables.names(), strings("b", "m", "z"))
    assert_equal(tables.get("m").value().root, UInt32(9))
    assert_strings(tables.get("m").value().columns, strings("a", "d"))
    assert_false(Bool(tables.get("n")))
    var b = tables.get("b").value().copy()
    assert_equal(b.column("y").value(), 1)
    assert_false(Bool(b.column("q")))


# Proves a value, a row and an error write the text Rust's `Debug` and `Display` write for them, and a row gives null past its values.
# Catches a message that differs from the Rust's, which the daemon logs and the tests compare.
def test_values_rows_and_errors_write_as_rust_writes_them() raises:
    assert_equal(String(Value.null()), "Null")
    assert_equal(String(Value.integer(-5)), "Integer(-5)")
    assert_equal(String(Value.real(1.5)), "Real(1.5)")
    assert_equal(String(Value.string("x")), 'Text("x")')
    assert_equal(String(Value.bytes(_bytes(1, 2))), "Blob([1, 2])")
    assert_equal(String(Value.bytes(_bytes())), "Blob([])")
    assert_true(Value.integer(1) != Value.integer(2))
    assert_true(Value.integer(1) != Value.real(1.0))
    assert_true(Value.real(1.0) == Value.real(1.0))
    assert_true(Value.bytes(_bytes(1)) != Value.bytes(_bytes(2)))
    var values = List[Value]()
    values.append(Value.null())
    values.append(Value.integer(5))
    var row = Row(1, values^)
    assert_equal(String(row), "Row { rowid: 1, values: [Null, Integer(5)] }")
    assert_equal(row.get(1), Value.integer(5))
    assert_equal(row.get(2), Value.null())
    assert_true(row != Row(2, List[Value]()))
    assert_equal(String(SqliteError.malformed("its page size")), "malformed: its page size")
    assert_equal(String(SqliteError.not_sqlite()), "not a SQLite database")
    assert_true(SqliteError.wal() != SqliteError.encoding())
    assert_equal(real_text(1.0), "1")
    assert_equal(real_text(-2.0), "-2")
    assert_equal(real_text(0.25), "0.25")
    assert_equal(real_text(2.5), "2.5")
    assert_equal(to_u64(-1), UInt64.max)
    assert_equal(to_u64(Int64.min), UInt64(1) << 63)
    assert_equal(to_u64(5), UInt64(5))
    assert_equal(_to_i64(UInt64.max), Int64(-1))
    assert_equal(_to_i64(UInt64(1) << 63), Int64.min)
    assert_equal(_to_i64(UInt64(5)), Int64(5))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
