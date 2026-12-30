# =============================================================================
# sqlite_read.mojo -- a read-only reader of a SQLite 3 database file, for rasdaemon's database.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/sqlite_read.rs: the tables its schema lists, and the rows of a table after a
# rowid.
#
# Why not SQLite (docs/design/mojo-hostkeeper.md, section 2.4, "The rasdaemon reader stays"): SQLite's readers take a shared
# lock that holds a writer back, and rasdaemon's writer must never be held back. So this reads the file format itself
# (SQLite's documented "Database File Format"): the header, the table b-trees (interior and leaf pages, with overflow pages)
# and the records of their cells. It reads table b-trees only, never an index, and writes nothing.
#
# No lock is taken. A read is judged afterwards instead (`steady`): it counts only when no write was in progress before it or
# after it (no hot rollback journal beside the file) and the file's change counter, which every write transaction moves, is
# the same after it as before; one that is not is tried again, up to `ATTEMPTS` times in all, then refused (`SqliteError.BUSY`).
# A database in WAL mode, whose newest pages are not in the file, is refused (`SqliteError.WAL`), and so is a text encoding
# other than UTF-8 (`SqliteError.ENCODING`).
#
# Bounded: a walk deeper than `MAX_DEPTH` or visiting more pages than the file holds is a malformed file, so a b-tree that
# loops ends; a record's payload past `MAX_PAYLOAD` is refused. Every offset is checked against its page, so a malformed
# file is an error, never a crash.
#
# Deviations from the Rust:
#   * komira's `libc` has no positioned read, and this package may declare no system call of its own, so a page is not read at
#     its offset: the file is read whole, by `Database.open()` and again at the start of each attempt of `steady`
#     (`Database.reload`), and a page is a copy of its bytes in that snapshot. The snapshot is bounded: a file past `MAX_FILE`
#     bytes is refused (an `IO` `SqliteError`, "its size is past the bound of ... bytes"). Reading the file once per attempt, between
#     the two reads of the change counter, is the Rust's judgement of a torn read, with the whole read of one attempt taken from
#     one snapshot; the change counter itself is read from the file, 100 bytes of a fresh open, before and after.
#   * The path is resolved with `real_path` and opened with `O_NOFOLLOW`, so a link at the path, or at the journal's, is
#     followed once, as `File::open` does; a link that loops, a path through a file and a directory in the journal's place are
#     an `IO` `SqliteError`; a journal whose link leads to nothing is no journal.
#   * `Result<T>` is a typed raise, and the closure `read` of `steady` is a value that conforms to `Attempt` and keeps what it
#     read in its fields (the pattern of the coordinator store's jobs); `TablesRead`, `MaxRowidRead` and `RowsAfterRead` are the
#     three reads of the Rust, and `steady_tables`, `steady_max_rowid` and `steady_rows_after` run them.
#   * The errors, the values, the tables and the record decoding are in `sqlite_read_format`, with their own deviations.
# =============================================================================

from hostkeeper_steps._sys import IoError, fstat_fd, open_nofollow, read_some, real_path

from hostkeeper_daemon_health.sqlite_read_format import (
    SqliteError,
    Row,
    Table,
    Tables,
    Value,
    _be32,
    _columns,
    _need,
    _record,
    _slice,
    _to_i64,
    _varint,
    ascii_lower,
)

comptime HEADER: Int = 100
"""The size of the file's header, at the start of page 1."""

comptime MAX_DEPTH: Int = 32
"""The deepest table b-tree read."""

comptime MAX_PAYLOAD: UInt64 = 1 << 20
"""The most bytes of one record's payload."""

comptime ATTEMPTS: Int = 3
"""How many times `steady` reads before it refuses."""

comptime MAX_FILE: Int = 256 * 1024 * 1024
"""The most bytes of a database file read (a deviation: the Rust reads the pages it walks, whatever the file's size)."""

comptime _MIN_USABLE: Int = 480
"""The fewest usable bytes of a page SQLite's format allows."""

comptime TABLE_INTERIOR: UInt8 = 0x05
"""The page type of an interior page of a table b-tree."""

comptime TABLE_LEAF: UInt8 = 0x0D
"""The page type of a leaf page of a table b-tree."""

comptime _JOURNAL_SUFFIX = "-journal"
"""What the path of a database's rollback journal ends in."""


def journal_magic() -> List[UInt8]:
    """The first 8 bytes of a rollback journal that holds a transaction (a hot journal)."""
    var out = List[UInt8]()
    out.append(0xD9)
    out.append(0xD5)
    out.append(0x05)
    out.append(0xF9)
    out.append(0x20)
    out.append(0xA1)
    out.append(0x63)
    out.append(0xD7)
    return out^


def _magic() -> String:
    """The first 16 bytes of every SQLite 3 database, as text (its last byte is NUL)."""
    return String("SQLite format 3") + String(chr(0))


struct Walk(Copyable, Movable):
    """What a walk of a b-tree has gathered."""

    var after: Int64
    """Only the rows whose rowid is greater."""
    var limit: Int
    """The most rows."""
    var rows: List[Row]
    """The rows so far."""
    var visits: Int
    """The pages visited."""

    def __init__(out self, after: Int64, limit: Int):
        self.after = after
        self.limit = limit
        self.rows = List[Row]()
        self.visits = 0


struct Node(Copyable, Movable):
    """A b-tree page's header."""

    var kind: UInt8
    """`TABLE_LEAF` or `TABLE_INTERIOR`."""
    var cells: Int
    """How many cells."""
    var pointers: Int
    """Where its cell pointers start."""
    var right: UInt32
    """The right-most child of an interior page."""
    var usable: Int
    """The usable bytes of a page."""

    def __init__(out self, kind: UInt8, cells: Int, pointers: Int, right: UInt32, usable: Int):
        self.kind = kind
        self.cells = cells
        self.pointers = pointers
        self.right = right
        self.usable = usable

    @staticmethod
    def of(page: List[UInt8], number: UInt32, usable: Int) raises SqliteError -> Self:
        """The header of `page`, which is page `number` of the file."""
        var start = HEADER if number == 1 else 0
        _need(page, start, 8)
        var kind = page[start]
        var cells = (Int(page[start + 3]) << 8) | Int(page[start + 4])
        if kind == TABLE_LEAF:
            return Self(kind, cells, start + 8, 0, usable)
        if kind == TABLE_INTERIOR:
            _need(page, start + 8, 4)
            return Self(kind, cells, start + 12, _be32(page, start + 8), usable)
        raise SqliteError.malformed("a page that is not of a table b-tree")

    def cell(self, page: List[UInt8], index: Int) raises SqliteError -> Int:
        """Where cell `index` starts."""
        var at_pointer = self.pointers + 2 * index
        _need(page, at_pointer, 2)
        var at = (Int(page[at_pointer]) << 8) | Int(page[at_pointer + 1])
        if at >= self.usable:
            raise SqliteError.malformed("a cell past its page")
        return at


def _read_all(path: String) raises IoError -> List[UInt8]:
    """The bytes of the file at `path`, a link followed once; a file past `MAX_FILE` bytes is refused."""
    var fd = open_nofollow(real_path(path), False)
    var size = fstat_fd(fd).size
    if size > MAX_FILE:
        raise IoError.own(IoError.INVALID_DATA, "its size is past the bound of " + String(MAX_FILE) + " bytes")
    var out = List[UInt8]()
    var chunk = List[UInt8]()
    while True:
        var n = read_some(fd, chunk, 65536)
        if n == 0:
            break
        if len(out) + n > MAX_FILE:
            raise IoError.own(IoError.INVALID_DATA, "its size is past the bound of " + String(MAX_FILE) + " bytes")
        out.extend(Span(chunk))
    return out^


def _read_head(path: String, cap: Int) raises IoError -> List[UInt8]:
    """At most `cap` bytes from the start of the file at `path`, a link followed once (a shorter file gives what it holds)."""
    var fd = open_nofollow(real_path(path), False)
    var chunk = List[UInt8]()
    _ = read_some(fd, chunk, cap)
    return chunk^


def _load(path: String) raises SqliteError -> List[UInt8]:
    """The snapshot of the file at `path`."""
    try:
        return _read_all(path)
    except e:
        raise SqliteError.io(e)


struct Database(Movable):
    """An open database file: the snapshot of the file's bytes as of the start of the last read."""

    var path: String
    """The file."""
    var data: List[UInt8]
    """The file's bytes as of the last `open` or `reload`."""
    var page_size: Int
    """The size of a page."""
    var usable: Int
    """The usable bytes of a page: its size less the space reserved at its end."""
    var pages: Int
    """The pages the snapshot holds."""

    def __init__(out self, path: String, var data: List[UInt8], page_size: Int, usable: Int):
        self.path = path.copy()
        self.pages = data.__len__() // page_size
        self.data = data^
        self.page_size = page_size
        self.usable = usable

    @staticmethod
    def open(path: String) raises SqliteError -> Self:
        """Reads the file at `path` and its header.

        Raises an `IO` `SqliteError` when it cannot be opened or read; `NOT_SQLITE`, `WAL`, `ENCODING` or `MALFORMED` by its header.
        """
        var data = _load(path)
        if data.__len__() < HEADER:
            raise SqliteError.not_sqlite()
        var magic_text = _magic()
        var magic = magic_text.as_bytes()
        for i in range(16):
            if data[i] != magic[i]:
                raise SqliteError.not_sqlite()
        var size = (Int(data[16]) << 8) | Int(data[17])
        if size == 1:
            size = 65536
        if size != 512 and size != 1024 and size != 2048 and size != 4096 and size != 8192 and size != 16384 and size != 32768 and size != 65536:
            raise SqliteError.malformed("its page size")
        # The write and read versions: 1 for a rollback journal, 2 for WAL.
        if data[18] == 2 or data[19] == 2:
            raise SqliteError.wal()
        if data[18] != 1 or data[19] != 1:
            raise SqliteError.malformed("its file format version")
        var usable = size - Int(data[20])
        if usable < _MIN_USABLE:
            raise SqliteError.malformed("its reserved space")
        var encoding = _be32(data, 56)
        if encoding != 0 and encoding != 1:
            raise SqliteError.encoding()
        return Self(path, data^, size, usable)

    def reload(mut self) raises SqliteError:
        """Reads the file again: its bytes and the pages it holds now (rasdaemon appends pages while the file is open)."""
        self.data = _load(self.path)
        self.pages = self.data.__len__() // self.page_size

    def counter(self) raises SqliteError -> UInt32:
        """The file's change counter, read again from the file's header."""
        var head: List[UInt8]
        try:
            head = _read_head(self.path, HEADER)
        except e:
            raise SqliteError.io(e)
        if head.__len__() < HEADER:
            raise SqliteError.io(IoError.own(IoError.INVALID_DATA, "failed to fill whole buffer"))
        return _be32(head, 24)

    def journal_hot(self) raises SqliteError -> Bool:
        """Whether a rollback journal holding a transaction is beside the file: a write is in progress, or one was cut off and
        not yet rolled back."""
        var journal = self.path + _JOURNAL_SUFFIX
        var head: List[UInt8]
        try:
            head = _read_head(journal, 8)
        except e:
            if e.kind == IoError.NOT_FOUND:
                return False
            raise SqliteError.io(e)
        return head == journal_magic()

    def page(self, number: UInt32) raises SqliteError -> List[UInt8]:
        """Page `number` (from 1), whole."""
        if number < 1 or Int(number) > self.pages:
            raise SqliteError.malformed("a page number past the file")
        return _slice(self.data, (Int(number) - 1) * self.page_size, self.page_size)

    def tables(self) raises SqliteError -> Tables:
        """The tables of the schema, by name (lowercase): every row of `sqlite_schema` of type `table`.

        Raises the read's own errors; `SqliteError.MALFORMED` when a table's row or `CREATE` statement is.
        """
        var tables = Tables()
        var rows = self.rows_after(1, Int64.MIN, Int.MAX)
        for i in range(len(rows)):
            var row = rows[i].copy()
            if row.get(0) != Value.string("table"):
                continue
            var name = row.get(1)
            var root = row.get(3)
            var sql = row.get(4)
            if name.kind != Value.TEXT or root.kind != Value.INTEGER or sql.kind != Value.TEXT:
                raise SqliteError.malformed("a table's row of the schema")
            if root.int_value < 0 or root.int_value > Int64(UInt32.MAX):
                raise SqliteError.malformed("a root page")
            var columns = _columns(sql.text)
            if not columns:
                raise SqliteError.malformed("a table's CREATE statement")
            tables.insert(Table(ascii_lower(name.text), UInt32(root.int_value), columns.value().copy()))
        return tables^

    def max_rowid(self, root: UInt32) raises SqliteError -> Optional[Int64]:
        """The largest rowid of the table whose root page is `root`; none when it has no row.

        Raises the read's own errors; `SqliteError.MALFORMED` when its b-tree is.
        """
        var number = root
        for _ in range(MAX_DEPTH):
            var page = self.page(number)
            var node = Node.of(page, number, self.usable)
            if node.kind == TABLE_LEAF:
                if node.cells == 0:
                    return None
                var at = node.cell(page, node.cells - 1)
                var size = _varint(page, at)
                var rowid = _varint(page, size.end)
                return Optional[Int64](_to_i64(rowid.value))
            number = node.right
        raise SqliteError.malformed("a b-tree deeper than its bound")

    def rows_after(self, root: UInt32, after: Int64, limit: Int) raises SqliteError -> List[Row]:
        """At most `limit` rows of the table whose root page is `root` whose rowid is greater than `after`, in rowid order.

        Raises the read's own errors; `SqliteError.MALFORMED` when the b-tree or a record is.
        """
        var walk = Walk(after, limit)
        self._walk(root, 0, walk)
        return walk.rows.copy()

    def _walk(self, number: UInt32, depth: Int, mut walk: Walk) raises SqliteError:
        walk.visits += 1
        if walk.visits > self.pages:
            raise SqliteError.malformed("a b-tree that loops")
        if depth >= MAX_DEPTH:
            raise SqliteError.malformed("a b-tree deeper than its bound")
        var page = self.page(number)
        var node = Node.of(page, number, self.usable)
        for index in range(node.cells):
            if walk.rows.__len__() >= walk.limit:
                return
            var at = node.cell(page, index)
            if node.kind == TABLE_LEAF:
                var size = _varint(page, at)
                var rowid_at = _varint(page, size.end)
                var rowid = _to_i64(rowid_at.value)
                if rowid > walk.after:
                    var payload = self._payload(page, rowid_at.end, size.value)
                    walk.rows.append(Row(rowid, _record(payload)))
            else:
                _need(page, at, 4)
                var child = _be32(page, at)
                var key = _varint(page, at + 4)
                if _to_i64(key.value) > walk.after:
                    self._walk(child, depth + 1, walk)
        # Walked when the rows are already in hand too: its first cell then ends it, so a walk that is full reads at most one
        # page more.
        if node.kind == TABLE_INTERIOR:
            self._walk(node.right, depth + 1, walk)

    def _payload(self, page: List[UInt8], at: Int, size: UInt64) raises SqliteError -> List[UInt8]:
        """The payload of a table leaf cell of `size` bytes whose local part starts at `at` of `page`, its overflow pages
        followed."""
        if size > MAX_PAYLOAD:
            raise SqliteError.malformed("a record past its bound")
        var total = Int(size)
        var usable = self.usable
        var most_local = usable - 35
        var least_local = (usable - 12) * 32 // 255 - 23
        var local = total
        if total > most_local:
            var spill = least_local + (total - least_local) % (usable - 4)
            local = spill if spill <= most_local else least_local
        _need(page, at, local)
        var payload = _slice(page, at, local)
        if local == total:
            return payload^
        _need(page, at + local, 4)
        var next = _be32(page, at + local)
        var hops = 0
        while payload.__len__() < total:
            hops += 1
            if next == 0 or hops > self.pages:
                raise SqliteError.malformed("an overflow chain")
            var overflow = self.page(next)
            next = _be32(overflow, 0)
            var part = total - payload.__len__()
            if part > usable - 4:
                part = usable - 4
            _need(overflow, 4, part)
            payload.extend(Span(overflow)[4 : 4 + part])
        return payload^


trait Attempt:
    """One read of a database that `steady` judges: it keeps what it read, and what it counts, in its fields."""

    def attempt(mut self, db: Database) raises SqliteError:
        """Reads `db`."""
        ...


def steady[R: Attempt](mut db: Database, mut read: R) raises SqliteError:
    """`read` over `db`, its file read again first, counted only when no write was in progress before or after it and the
    file's change counter did not move during it; tried up to `ATTEMPTS` times. A read that failed is judged the same way: one a
    write crossed (a torn walk can look malformed) is tried again, and one no write crossed is the file's own error.

    Raises `SqliteError.BUSY` when no attempt was steady; the error of a read no write crossed; the journal's or header's error
    at once.
    """
    for _ in range(ATTEMPTS):
        if db.journal_hot():
            continue
        var before = db.counter()
        db.reload()
        var failure = Optional[SqliteError]()
        try:
            read.attempt(db)
        except e:
            failure = Optional[SqliteError](e^)
        var crossed = db.counter() != before or db.journal_hot()
        if not crossed:
            if failure:
                raise failure.value().copy()
            return
    raise SqliteError.busy()


struct TablesRead(Attempt, Movable):
    """The read of `Database.tables`."""

    var found: Tables
    """The tables of the last attempt."""

    def __init__(out self):
        self.found = Tables()

    def attempt(mut self, db: Database) raises SqliteError:
        self.found = db.tables()


struct MaxRowidRead(Attempt, Movable):
    """The read of `Database.max_rowid` of a table."""

    var root: UInt32
    """The table's root page."""
    var found: Optional[Int64]
    """The largest rowid of the last attempt."""

    def __init__(out self, root: UInt32):
        self.root = root
        self.found = Optional[Int64]()

    def attempt(mut self, db: Database) raises SqliteError:
        self.found = db.max_rowid(self.root)


struct RowsAfterRead(Attempt, Movable):
    """The read of `Database.rows_after` of a table."""

    var root: UInt32
    """The table's root page."""
    var after: Int64
    """Only the rows whose rowid is greater."""
    var limit: Int
    """The most rows."""
    var found: List[Row]
    """The rows of the last attempt."""

    def __init__(out self, root: UInt32, after: Int64, limit: Int):
        self.root = root
        self.after = after
        self.limit = limit
        self.found = List[Row]()

    def attempt(mut self, db: Database) raises SqliteError:
        self.found = db.rows_after(self.root, self.after, self.limit)


def steady_tables(mut db: Database) raises SqliteError -> Tables:
    """The tables of `db`, read steadily."""
    var read = TablesRead()
    steady(db, read)
    return read.found.copy()


def steady_max_rowid(mut db: Database, root: UInt32) raises SqliteError -> Optional[Int64]:
    """The largest rowid of the table at `root`, read steadily."""
    var read = MaxRowidRead(root)
    steady(db, read)
    return read.found


def steady_rows_after(mut db: Database, root: UInt32, after: Int64, limit: Int) raises SqliteError -> List[Row]:
    """At most `limit` rows after `after` of the table at `root`, read steadily."""
    var read = RowsAfterRead(root, after, limit)
    steady(db, read)
    return read.found.copy()


def exists(path: String) raises SqliteError -> Bool:
    """Whether a file is at `path`: false when it is not there; the error of a look that failed.

    Raises an `IO` `SqliteError` when the look fails other than for want of the file.
    """
    try:
        _ = real_path(path)
        return True
    except e:
        if e.kind == IoError.NOT_FOUND:
            return False
        raise SqliteError.io(e)
