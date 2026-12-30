# =============================================================================
# test_sqlite_read_pages.mojo -- the reader of the SQLite file format against files built page by page, each broken in one way:
# every one an error, and none a crash.
# =============================================================================
#
# The port of the four tests of crates/hostkeeper-daemon/tests/sqlite_read.rs that build their files byte by byte:
# a_broken_header_is_refused_by_what_is_wrong, a_broken_schema_row_is_refused, broken_pages_and_cells_are_refused and
# a_b_tree_that_loops_or_is_too_deep_ends. The other eight are in test_sqlite_read.mojo. Not ported: none.
#
# Where the Mojo differs from the Rust: the files are built by `testing_ras_pages` (the Rust's helpers `varint`, `record`, `cell`,
# `page`, `leaf`, `interior`, `header`, `built`); the closure that patches a header is a list of `Poke`s; the table of header cases
# is written out case by case; a SQLite error is compared to the one the Rust compares (`SqliteError.malformed("...")`).
# Added cases (they reach lines of the reader the Rust cases do not): a text longer than what is left of its record's payload
# but not than the payload, and a statement with its closing parenthesis before its opening one.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_health.sqlite_read import MAX_DEPTH, Database
from hostkeeper_daemon_health.sqlite_read_format import Row, SqliteError, Value
from hostkeeper_daemon_health.testing_ras import opened, put_bytes, refused, strings
from hostkeeper_daemon_health.testing_ras_pages import (
    Child,
    Poke,
    V,
    be16,
    be32,
    built,
    cell,
    cells_of,
    interior,
    leaf,
    no_pokes,
    page,
    pages_of,
    record,
    varint,
    with_page,
    zeros,
)
from hostkeeper_daemon_health.testing_scratch import Scratch


def _malformed(what: String) -> SqliteError:
    return SqliteError.malformed(what)


def _one(value: V) -> List[V]:
    var out = List[V]()
    out.append(value.copy())
    return out^


def _bytes(*items: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(items)):
        out.append(UInt8(items[i]))
    return out^


def _joined(*parts: List[UInt8]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(parts)):
        out.extend(Span(parts[i]))
    return out^


def _poke(at: Int, *bytes: Int) -> List[Poke]:
    var out = List[Poke]()
    for i in range(len(bytes)):
        out.append(Poke(at + i, UInt8(bytes[i])))
    return out^


def _rows_error(db: Database, root: UInt32, after: Int64, limit: Int) raises -> SqliteError:
    """The error `rows_after` raises."""
    try:
        _ = db.rows_after(root, after, limit)
    except e:
        return e^
    raise Error("the rows were read")


def _max_error(db: Database, root: UInt32) raises -> SqliteError:
    """The error `max_rowid` raises."""
    try:
        _ = db.max_rowid(root)
    except e:
        return e^
    raise Error("the largest rowid was read")


def _tables_error(db: Database) raises -> SqliteError:
    """The error `tables` raises."""
    try:
        _ = db.tables()
    except e:
        return e^
    raise Error("the schema was read")


def _schema(dir: Scratch, name: String, *values: V) raises -> Database:
    """A file whose page 1 is a schema of one row of `values`, open."""
    var list = List[V]()
    for i in range(len(values)):
        list.append(values[i].copy())
    return opened(built(dir, name, pages_of(leaf(100, cells_of(cell(1, record(list))))), no_pokes()))


def _values(only: Value) -> List[Value]:
    var out = List[Value]()
    out.append(only.copy())
    return out^


# Proves a header that is not SQLite's, or breaks it, is refused by what is wrong: too short, no magic, a page size that is none, a
# file format version that is neither, a WAL version, too much reserved space, an encoding past UTF-16; that a page size of 1 is
# 65536; and that a directory or no file cannot be read. Catches a header field taken on trust, or an error that is a crash.
def test_a_broken_header_is_refused_by_what_is_wrong() raises:
    var dir = Scratch.new("pages_header")
    var short = dir.join("short.db")
    put_bytes(short, zeros(50))
    assert_equal(refused(short), SqliteError.not_sqlite())
    var magic = dir.join("magic.db")
    put_bytes(magic, zeros(100))
    assert_equal(refused(magic), SqliteError.not_sqlite())
    assert_equal(String(SqliteError.not_sqlite()), "not a SQLite database")
    var empty = List[List[UInt8]]()
    var size = built(dir, "size.db", pages_of(leaf(100, empty)), _poke(16, 0x03, 0xE8))
    assert_equal(refused(size), _malformed("its page size"))
    var version = built(dir, "version.db", pages_of(leaf(100, empty)), _poke(18, 3, 3))
    assert_equal(refused(version), _malformed("its file format version"))
    var write_version = built(dir, "version-write.db", pages_of(leaf(100, empty)), _poke(18, 3, 1))
    assert_equal(refused(write_version), _malformed("its file format version"))
    var wal_write = built(dir, "wal-write.db", pages_of(leaf(100, empty)), _poke(18, 2))
    assert_equal(refused(wal_write), SqliteError.wal())
    var wal = built(dir, "wal-read.db", pages_of(leaf(100, empty)), _poke(19, 2))
    assert_equal(refused(wal), SqliteError.wal())
    var reserved = built(dir, "reserved.db", pages_of(leaf(100, empty)), _poke(20, 100))
    assert_equal(refused(reserved), _malformed("its reserved space"))
    var encoding = built(dir, "encoding.db", pages_of(leaf(100, empty)), _poke(59, 3))
    assert_equal(refused(encoding), SqliteError.encoding())
    var utf8 = built(dir, "utf8.db", pages_of(leaf(100, empty)), _poke(59, 0))
    assert_equal(len(opened(utf8).tables().items), 0)
    var big = leaf(100, empty)
    for _ in range(65536 - 512):
        big.append(0)
    var big_path = built(dir, "big.db", pages_of(big), _poke(16, 0, 1))
    var big_db = opened(big_path)
    assert_equal(big_db.page_size, 65536)
    assert_equal(len(big_db.tables().items), 0)
    assert_equal(refused(dir.path).kind, SqliteError.IO)
    assert_equal(refused(dir.join("none.db")).kind, SqliteError.IO)
    assert_equal(String(_malformed("its page size")), "malformed: its page size")
    _ = dir^


# Proves a schema row of a table that breaks its shape is refused: a name that is no text, a root page out of range, a statement
# with no column list; and a root page past the file, or 0, is refused when it is read. Catches a broken schema row passed over
# silently, or a root page read from outside the file.
def test_a_broken_schema_row_is_refused() raises:
    var dir = Scratch.new("pages_schema")
    var name = _schema(
        dir, "name.db", V.text("table"), V.integer(5), V.text("t"), V.integer(2), V.text("CREATE TABLE t (a)")
    )
    assert_equal(_tables_error(name), _malformed("a table's row of the schema"))
    var root = _schema(
        dir, "root.db", V.text("table"), V.text("t"), V.text("t"), V.integer(-1), V.text("CREATE TABLE t (a)")
    )
    assert_equal(_tables_error(root), _malformed("a root page"))
    var past = _schema(
        dir, "past.db", V.text("table"), V.text("t"), V.text("t"), V.integer(4294967296), V.text("CREATE TABLE t (a)")
    )
    assert_equal(_tables_error(past), _malformed("a root page"))
    var sql = _schema(dir, "sql.db", V.text("table"), V.text("t"), V.text("t"), V.integer(2), V.text("CREATE TABLE t"))
    assert_equal(_tables_error(sql), _malformed("a table's CREATE statement"))
    var backwards = _schema(
        dir, "backwards.db", V.text("table"), V.text("t"), V.text("t"), V.integer(2), V.text("CREATE TABLE t )(")
    )
    assert_equal(_tables_error(backwards), _malformed("a table's CREATE statement"))
    var far = _schema(
        dir, "far.db", V.text("table"), V.text("t"), V.text("t"), V.integer(9), V.text("CREATE TABLE t (a)")
    )
    var tables = far.tables()
    assert_equal(tables.get("t").value().root, UInt32(9))
    assert_equal(_rows_error(far, 9, 0, 1), _malformed("a page number past the file"))
    assert_equal(_rows_error(far, 0, 0, 1), _malformed("a page number past the file"))
    var other = _schema(
        dir, "other.db", V.text("index"), V.text("i"), V.text("t"), V.integer(7), V.text("CREATE INDEX i ON t (a)")
    )
    assert_equal(len(other.tables().items), 0)
    _ = dir^


# Proves pages and cells that break the format are refused by what is wrong: an index page where a table page belongs, a cell pointer
# past the usable page, pointers past the page, a varint that runs off the page, a record header longer than its payload, a reserved
# serial type, a text longer than the record, a payload past its bound, an overflow chain that ends early, one that loops, an
# interior page pointing at page 0. Catches any of these read as data, or a crash on an offset past a page.
def test_broken_pages_and_cells_are_refused() raises:
    var dir = Scratch.new("pages_cells")
    var none = List[List[UInt8]]()
    var index_page = with_page(dir, "index.db", page(0x0A, 0, none, 0))
    assert_equal(_rows_error(index_page, 2, 0, 1), _malformed("a page that is not of a table b-tree"))
    assert_equal(_max_error(index_page, 2), _malformed("a page that is not of a table b-tree"))

    var pointer = leaf(0, cells_of(cell(1, record(_one(V.integer(1))))))
    pointer[8] = be16(600)[0]
    pointer[9] = be16(600)[1]
    var pointer_db = with_page(dir, "pointer.db", pointer)
    assert_equal(_rows_error(pointer_db, 2, 0, 1), _malformed("a cell past its page"))

    var many = leaf(0, none)
    many[3] = be16(300)[0]
    many[4] = be16(300)[1]
    var many_db = with_page(dir, "many.db", many)
    assert_equal(_max_error(many_db, 2), _malformed("a field past its page"))

    var runs_off = leaf(0, cells_of(_bytes(0x01)))
    runs_off[512 - 2] = 0xFF
    runs_off[512 - 1] = 0xFF
    runs_off[8] = be16(512 - 2)[0]
    runs_off[9] = be16(512 - 2)[1]
    var runs_off_db = with_page(dir, "varint.db", runs_off)
    assert_equal(_rows_error(runs_off_db, 2, 0, 1), _malformed("a varint past its page"))

    var names = strings("header.db", "zero-header.db", "serial.db", "text.db", "short-text.db")
    var payloads = List[List[UInt8]]()
    payloads.append(_bytes(0x7F))
    payloads.append(_bytes(0x00))
    payloads.append(_bytes(0x02, 10))
    payloads.append(_bytes(0x02, 13 + 2 * 50, ord("a"), ord("b")))
    payloads.append(_bytes(0x02, 13 + 2 * 3, ord("a")))
    var errors = List[SqliteError]()
    errors.append(_malformed("a record's header"))
    errors.append(_malformed("a record's header"))
    errors.append(_malformed("a reserved serial type"))
    errors.append(_malformed("a field past its page"))
    errors.append(_malformed("a field past its page"))
    for i in range(len(names)):
        var db = with_page(dir, names[i], leaf(0, cells_of(cell(1, payloads[i]))))
        assert_equal(_rows_error(db, 2, 0, 1), errors[i], names[i])

    var huge = _joined(varint(2000000), varint(1), zeros(8))
    var huge_db = with_page(dir, "huge.db", leaf(0, cells_of(huge)))
    assert_equal(_rows_error(huge_db, 2, 0, 1), _malformed("a record past its bound"))

    # 600 bytes on a 512-byte page: 92 local bytes, then the first overflow page, here none.
    var ends = _joined(varint(600), varint(1), zeros(92), be32(0))
    var ends_db = with_page(dir, "ends.db", leaf(0, cells_of(ends)))
    assert_equal(_rows_error(ends_db, 2, 0, 1), _malformed("an overflow chain"))

    # 600 bytes again, but the page ends before the link to the first overflow page does: a cell that is the last 94 bytes of its
    # page and whose local part is 92 bytes has no room for the 4 bytes of the link.
    var no_link = _joined(varint(600), varint(1), zeros(92))
    var no_link_db = with_page(dir, "no-link.db", leaf(0, cells_of(no_link)))
    assert_equal(_rows_error(no_link_db, 2, 0, 1), _malformed("a field past its page"))

    # 900000 bytes: 332 local bytes, then page 3, which links to itself.
    var loops = _joined(varint(900000), varint(1), zeros(332), be32(3))
    var overflow = zeros(512)
    overflow[3] = 3
    var loops_path = built(dir, "loops.db", pages_of(leaf(100, none), leaf(0, cells_of(loops)), overflow), no_pokes())
    assert_equal(_rows_error(opened(loops_path), 2, 0, 1), _malformed("an overflow chain"))

    var zero_children = List[Child]()
    zero_children.append(Child(0, 5))
    var zero = with_page(dir, "zero.db", interior(zero_children, 0))
    assert_equal(_rows_error(zero, 2, 0, 1), _malformed("a page number past the file"))
    _ = dir^


# Proves a b-tree that loops ends as malformed when its walk visits more pages than the file holds, one deeper than its bound when
# it is deeper than `MAX_DEPTH`, and the largest rowid's walk down the right-most children stops at the same depth. Catches a
# malformed file that walks forever, or overflows the stack.
def test_a_b_tree_that_loops_or_is_too_deep_ends() raises:
    var dir = Scratch.new("pages_loops")
    var none = List[Child]()
    var looped = with_page(dir, "self.db", interior(none, 2))
    assert_equal(_rows_error(looped, 2, 0, 1), _malformed("a b-tree that loops"))
    assert_equal(_max_error(looped, 2), _malformed("a b-tree deeper than its bound"))
    var last = UInt32(MAX_DEPTH) + 9
    var pages = pages_of(leaf(100, List[List[UInt8]]()))
    for n in range(2, Int(last)):
        pages.append(interior(none, UInt32(n + 1)))
    pages.append(leaf(0, cells_of(cell(7, record(_one(V.integer(7)))))))
    var deep = opened(built(dir, "deep.db", pages^, no_pokes()))
    assert_equal(_rows_error(deep, 2, 0, 1), _malformed("a b-tree deeper than its bound"))
    assert_equal(_max_error(deep, 2), _malformed("a b-tree deeper than its bound"))
    assert_equal(deep.max_rowid(last - 2).value(), Int64(7))
    var rows = deep.rows_after(last - 2, 0, 1)
    assert_equal(len(rows), 1)
    assert_equal(rows[0], Row(7, _values(Value.integer(7))))
    var null = with_page(dir, "null.db", leaf(0, cells_of(cell(1, record(_one(V.raw(0, List[UInt8]())))))))
    var null_rows = null.rows_after(2, 0, 1)
    assert_equal(len(null_rows), 1)
    assert_equal(null_rows[0], Row(1, _values(Value.null())))
    assert_equal(null.max_rowid(2).value(), Int64(1))
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
