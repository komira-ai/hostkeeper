# =============================================================================
# sqlite_read_format.mojo -- what the reader of SQLite's file format reads: errors, values, rows, tables, records.
# =============================================================================
#
# The port of the types and the pure functions of crates/hostkeeper-daemon/src/sqlite_read.rs: `SqliteError`, `Value`, `Row`,
# `Table`, the varint, the record and its serial types, and the columns of a `CREATE TABLE` statement. The file, its pages and
# the reads that are judged `steady` are in `sqlite_read`.
#
# Deviations from the Rust (the others are in `sqlite_read`):
#   * The `BTreeMap` of tables is `Tables`, a list sorted by name with the lookup `get`; a `Table` holds its `name`.
#   * `Value::Real` is read from its 8 bytes as an IEEE 754 double as Rust does; Rust's `Display` of a real (a column read as
#     text, in `rasdaemon`) is written by `real_text`.
#   * The names of the schema are lowercased as ASCII (Rust's `to_lowercase` is Unicode's), and a definition is trimmed of
#     Unicode white space at both ends where Rust trims the start only (a quoted name that is never closed keeps its trailing
#     white space in Rust, loses it here).
# =============================================================================

from std.memory import bitcast

from hostkeeper_steps._sys import IoError
from hostkeeper_steps._text import trim, utf8_lossy

struct SqliteError(Copyable, Equatable, Movable, Writable):
    """Why the database could not be read. `write_to` is the Rust `Display` text."""

    comptime IO: Int = 0
    """The file could not be opened or read (`text` is the system's reason)."""
    comptime NOT_SQLITE: Int = 1
    """The file does not start with SQLite's header."""
    comptime WAL: Int = 2
    """The database is in WAL mode."""
    comptime ENCODING: Int = 3
    """The database's text is not UTF-8."""
    comptime BUSY: Int = 4
    """A write was in progress, or happened, at each of the `ATTEMPTS` reads."""
    comptime MALFORMED: Int = 5
    """The file breaks the format (`text` is what was found wrong)."""

    var kind: Int
    """Which of the six this is."""
    var text: String
    """`IO` and `MALFORMED` only: the reason."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def io(source: IoError) -> Self:
        """`SqliteError::Io`: the error of the system as text."""
        return Self(Self.IO, String(source))

    @staticmethod
    def not_sqlite() -> Self:
        """`SqliteError::NotSqlite`."""
        return Self(Self.NOT_SQLITE, String())

    @staticmethod
    def wal() -> Self:
        """`SqliteError::Wal`."""
        return Self(Self.WAL, String())

    @staticmethod
    def encoding() -> Self:
        """`SqliteError::Encoding`."""
        return Self(Self.ENCODING, String())

    @staticmethod
    def busy() -> Self:
        """`SqliteError::Busy`."""
        return Self(Self.BUSY, String())

    @staticmethod
    def malformed(what: String) -> Self:
        """`SqliteError::Malformed`: what was found wrong."""
        return Self(Self.MALFORMED, what)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write("cannot be read: ", self.text)
        elif self.kind == Self.NOT_SQLITE:
            writer.write("not a SQLite database")
        elif self.kind == Self.WAL:
            writer.write("the database is in WAL mode")
        elif self.kind == Self.ENCODING:
            writer.write("its text encoding is not UTF-8")
        elif self.kind == Self.BUSY:
            writer.write("the database was being written")
        else:
            writer.write("malformed: ", self.text)


struct Value(Copyable, Equatable, Movable, Writable):
    """One value of a record."""

    comptime NULL: Int = 0
    """No value."""
    comptime INTEGER: Int = 1
    """A signed integer of up to 8 bytes."""
    comptime REAL: Int = 2
    """An IEEE 754 double."""
    comptime TEXT: Int = 3
    """UTF-8 text (an ill-formed one lossily, as `String::from_utf8_lossy`)."""
    comptime BLOB: Int = 4
    """Bytes."""

    var kind: Int
    """Which of the five this is; the field of the kind holds the value, the others their defaults."""
    var int_value: Int64
    """`INTEGER` only."""
    var real_value: Float64
    """`REAL` only."""
    var text: String
    """`TEXT` only."""
    var blob: List[UInt8]
    """`BLOB` only."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.int_value = 0
        self.real_value = 0.0
        self.text = String()
        self.blob = List[UInt8]()

    @staticmethod
    def null() -> Self:
        """`Value::Null`."""
        return Self(Self.NULL)

    @staticmethod
    def integer(n: Int64) -> Self:
        """`Value::Integer`."""
        var value = Self(Self.INTEGER)
        value.int_value = n
        return value^

    @staticmethod
    def real(x: Float64) -> Self:
        """`Value::Real`."""
        var value = Self(Self.REAL)
        value.real_value = x
        return value^

    @staticmethod
    def string(text: String) -> Self:
        """`Value::Text`."""
        var value = Self(Self.TEXT)
        value.text = text.copy()
        return value^

    @staticmethod
    def bytes(blob: List[UInt8]) -> Self:
        """`Value::Blob`."""
        var value = Self(Self.BLOB)
        value.blob = blob.copy()
        return value^

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.INTEGER:
            return self.int_value == other.int_value
        if self.kind == Self.REAL:
            return self.real_value == other.real_value
        if self.kind == Self.TEXT:
            return self.text == other.text
        if self.kind == Self.BLOB:
            return self.blob == other.blob
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it, for a text without escapes: `Integer(5)`, `Text("x")`, `Blob([1, 2])`."""
        if self.kind == Self.INTEGER:
            writer.write("Integer(", self.int_value, ")")
        elif self.kind == Self.REAL:
            writer.write("Real(", self.real_value, ")")
        elif self.kind == Self.TEXT:
            writer.write('Text("', self.text, '")')
        elif self.kind == Self.BLOB:
            writer.write("Blob([")
            for i in range(len(self.blob)):
                if i > 0:
                    writer.write(", ")
                writer.write(self.blob[i])
            writer.write("])")
        else:
            writer.write("Null")


struct Row(Copyable, Equatable, Movable, Writable):
    """One row of a table: its rowid and its values, in the order of the table's columns. A row written before a column was
    added has fewer values; the ones it lacks are read as `Value.null()` (`get`)."""

    var rowid: Int64
    """The row's key."""
    var values: List[Value]
    """Its values."""

    def __init__(out self, rowid: Int64, var values: List[Value]):
        self.rowid = rowid
        self.values = values^

    def get(self, index: Int) -> Value:
        """The value of column `index`; null past the row's values."""
        if index < len(self.values):
            return self.values[index].copy()
        return Value.null()

    def __eq__(self, other: Self) -> Bool:
        return self.rowid == other.rowid and self.values == other.values

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Row { rowid: ", self.rowid, ", values: [")
        for i in range(len(self.values)):
            if i > 0:
                writer.write(", ")
            writer.write(self.values[i])
        writer.write("] }")


struct Table(Copyable, Movable):
    """A table the schema lists: its name and root page, and its columns' names, in order, lowercased."""

    var name: String
    """The table's name, lowercased."""
    var root: UInt32
    """Its root page."""
    var columns: List[String]
    """Its columns' names, in order, lowercased."""

    def __init__(out self, name: String, root: UInt32, var columns: List[String]):
        self.name = name.copy()
        self.root = root
        self.columns = columns^

    def column(self, name: String) -> Optional[Int]:
        """The index of the column named `name` (lowercase); none when the table has no such column."""
        for i in range(len(self.columns)):
            if self.columns[i] == name:
                return Optional[Int](i)
        return None


struct Tables(Copyable, Movable):
    """The tables of the schema by name, in the order of their names (the `BTreeMap` of the Rust)."""

    var items: List[Table]
    """The tables, sorted by name."""

    def __init__(out self):
        self.items = List[Table]()

    def insert(mut self, var table: Table):
        """Adds `table` at its place by name; a table of that name already held is replaced."""
        var at = 0
        while at < len(self.items) and self.items[at].name < table.name:
            at += 1
        if at < len(self.items) and self.items[at].name == table.name:
            self.items[at] = table^
        else:
            self.items.insert(at, table^)

    def get(self, name: String) -> Optional[Table]:
        """The table named `name` (lowercase); none when the schema lists none."""
        for i in range(len(self.items)):
            if self.items[i].name == name:
                return Optional[Table](self.items[i].copy())
        return None

    def names(self) -> List[String]:
        """The names of the tables, in order."""
        var out = List[String]()
        for i in range(len(self.items)):
            out.append(self.items[i].name.copy())
        return out^


struct Varint(Copyable, Movable):
    """A varint read, and where it ended."""

    var value: UInt64
    """What it holds."""
    var end: Int
    """The offset after it."""

    def __init__(out self, value: UInt64, end: Int):
        self.value = value
        self.end = end


def _need(bytes: List[UInt8], at: Int, len: Int) raises SqliteError:
    """Fails unless `len` bytes of `bytes` start at `at`."""
    if at < 0 or len < 0 or at > bytes.__len__() or len > bytes.__len__() - at:
        raise SqliteError.malformed("a field past its page")


def _slice(bytes: List[UInt8], at: Int, len: Int) -> List[UInt8]:
    """`len` bytes of `bytes` from `at`, which the caller has checked."""
    var out = List[UInt8](capacity=len)
    for i in range(at, at + len):
        out.append(bytes[i])
    return out^


def _be32(bytes: List[UInt8], at: Int) -> UInt32:
    """The big-endian `u32` at `at` of `bytes`, which holds 4 bytes there."""
    return (UInt32(bytes[at]) << 24) | (UInt32(bytes[at + 1]) << 16) | (UInt32(bytes[at + 2]) << 8) | UInt32(bytes[at + 3])


def _to_i64(bits: UInt64) -> Int64:
    """The two's complement integer of the 64 bits `bits` (Rust's `cast_signed`)."""
    if bits < (UInt64(1) << 63):
        return Int64(bits)
    return Int64(bits - (UInt64(1) << 63)) + Int64.min


def to_u64(n: Int64) -> UInt64:
    """The 64 bits of the two's complement integer `n` (Rust's `cast_unsigned`)."""
    if n >= 0:
        return UInt64(n)
    return UInt64(n - Int64.min) + (UInt64(1) << 63)


def _varint(bytes: List[UInt8], at: Int) raises SqliteError -> Varint:
    """The varint at `at` of `bytes` and where it ends: at most 9 bytes, seven bits of each of the first eight and the whole
    ninth."""
    var value: UInt64 = 0
    for i in range(8):
        var b = _byte(bytes, at + i)
        value = (value << 7) | UInt64(b & 0x7F)
        if (b & 0x80) == 0:
            return Varint(value, at + i + 1)
    var last = _byte(bytes, at + 8)
    return Varint((value << 8) | UInt64(last), at + 9)


def _byte(bytes: List[UInt8], at: Int) raises SqliteError -> UInt8:
    """The byte at `at` of `bytes`."""
    if at >= bytes.__len__():
        raise SqliteError.malformed("a varint past its page")
    return bytes[at]


struct _Decoded(Copyable, Movable):
    """A record value and the bytes it took."""

    var value: Value
    var len: Int

    def __init__(out self, var value: Value, len: Int):
        self.value = value^
        self.len = len


def _int_of(body: List[UInt8], at: Int, len: Int) raises SqliteError -> _Decoded:
    """The big-endian two's complement integer of `len` bytes at `at` of `body`."""
    _need(body, at, len)
    var value = Int64(Int(body[at]) - (256 if body[at] >= 128 else 0))
    for i in range(1, len):
        value = (value << 8) | Int64(body[at + i])
    return _Decoded(Value.integer(value), len)


def _value(serial: UInt64, body: List[UInt8], at: Int) raises SqliteError -> _Decoded:
    """The value of serial type `serial` at `at` of `body`, and its length."""
    if serial == 0:
        return _Decoded(Value.null(), 0)
    if serial <= 4:
        return _int_of(body, at, Int(serial))
    if serial == 5:
        return _int_of(body, at, 6)
    if serial == 6:
        return _int_of(body, at, 8)
    if serial == 7:
        _need(body, at, 8)
        var bits: UInt64 = 0
        for i in range(8):
            bits = (bits << 8) | UInt64(body[at + i])
        return _Decoded(Value.real(bitcast[DType.float64, 1](bits)), 8)
    if serial == 8:
        return _Decoded(Value.integer(0), 0)
    if serial == 9:
        return _Decoded(Value.integer(1), 0)
    if serial == 10 or serial == 11:
        raise SqliteError.malformed("a reserved serial type")
    var len = (serial - 12) // 2
    if len > UInt64(body.__len__()):
        raise SqliteError.malformed("a field past its page")
    _need(body, at, Int(len))
    var bytes = _slice(body, at, Int(len))
    if serial % 2 == 0:
        return _Decoded(Value.bytes(bytes), Int(len))
    return _Decoded(Value.string(utf8_lossy(Span(bytes))), Int(len))


def _record(payload: List[UInt8]) raises SqliteError -> List[Value]:
    """The values of the record `payload`."""
    var head = _varint(payload, 0)
    var at = head.end
    if head.value > UInt64(payload.__len__()) or Int(head.value) < at:
        raise SqliteError.malformed("a record's header")
    var header_end = Int(head.value)
    var body = header_end
    var values = List[Value]()
    while at < header_end:
        var serial = _varint(payload, at)
        at = serial.end
        var decoded = _value(serial.value, payload, body)
        body += decoded.len
        values.append(decoded.value.copy())
    return values^


def ascii_lower(text: String) -> String:
    """`text` with its ASCII capitals made small."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        if b >= UInt8(ord("A")) and b <= UInt8(ord("Z")):
            out.append(b + 32)
        else:
            out.append(b)
    return String(unsafe_from_utf8=Span(out))


def _closing(open: UInt8) -> UInt8:
    """The character that closes a quote opened by `open`."""
    if open == UInt8(ord("[")):
        return UInt8(ord("]"))
    return open


def _split_top(body: String) -> List[String]:
    """`body` split at the commas outside parentheses and quotes."""
    var parts = List[String]()
    var bytes = body.as_bytes()
    var depth = 0
    var quote = 0
    var start = 0
    for at in range(len(bytes)):
        var c = bytes[at]
        if quote != 0:
            if Int(c) == quote:
                quote = 0
        elif c == UInt8(ord('"')) or c == UInt8(ord("'")) or c == UInt8(ord("`")) or c == UInt8(ord("[")):
            quote = Int(_closing(c))
        elif c == UInt8(ord("(")):
            depth += 1
        elif c == UInt8(ord(")")):
            if depth > 0:
                depth -= 1
        elif c == UInt8(ord(",")) and depth == 0:
            parts.append(String(body[byte=start:at]))
            start = at + 1
    parts.append(String(body[byte=start:]))
    return parts^


def _is_constraint(word: String) -> Bool:
    """Whether `word` starts a table constraint, which names no column."""
    var lower = ascii_lower(word)
    return lower == "constraint" or lower == "primary" or lower == "unique" or lower == "check" or lower == "foreign"


def _columns(sql: String) -> Optional[List[String]]:
    """The columns' names, lowercased, of the `CREATE TABLE` statement `sql`: the first word of each definition between its
    outer parentheses that is not a table constraint, unquoted. None when the statement has no parenthesized list."""
    var open = sql.find("(").or_else(-1)
    if open < 0:
        return None
    var close = sql.rfind(")").or_else(-1)
    if close <= open:
        return None
    var columns = List[String]()
    var parts = _split_top(String(sql[byte = open + 1 : close]))
    for i in range(len(parts)):
        var part = trim(parts[i])
        var name = String()
        if part.byte_length() > 0:
            var first = part.as_bytes()[0]
            if first == UInt8(ord('"')) or first == UInt8(ord("`")) or first == UInt8(ord("[")):
                var rest = String(part[byte=1:])
                var bytes = rest.as_bytes()
                var end = len(bytes)
                for k in range(len(bytes)):
                    if bytes[k] == _closing(first):
                        end = k
                        break
                name = String(rest[byte=:end])
            else:
                var words = part.split()
                if len(words) > 0 and not _is_constraint(String(words[0])):
                    name = String(words[0])
        if name.byte_length() > 0:
            columns.append(ascii_lower(name))
    return Optional[List[String]](columns^)




def real_text(x: Float64) -> String:
    """A real as Rust's `Display` writes it for the values of a database's columns: an integral value without a fraction
    (`1`, not `1.0`), any other as its shortest text that reads back as the same real (a deviation for the exponent forms of
    very large and very small values, which Rust writes out in full)."""
    var text = String(x)
    if text.endswith(".0"):
        return String(text[byte = 0 : text.byte_length() - 2])
    return text^
