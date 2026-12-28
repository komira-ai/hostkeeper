# =============================================================================
# rows.mojo -- the rows of the store's tables as values in memory, and the statements that write them.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/rows.rs (`docs/design/coordinator-storage.md`, section
# 4.1). A part of the state (the desired state, the operations state, the verdicts) is turned into `Tables`: for each of
# its tables, its rows by primary key. A commit turns the state before and after into rows and writes only the rows
# that differ (`changes`): a key gone is deleted, a key new or changed is written over. A load reads every row of each
# table (`Table.rows_of`) and turns the rows back into the state.
#
# Differences from the Rust code:
# - Rust's `Rows` is a `BTreeMap<Vec<KeyVal>, Vec<Val>>` and `Tables` a `BTreeMap<&'static str, Rows>`. `Rows` is a
#   struct of two sorted lists in the order of `Vec<KeyVal>` (`KeyVal` text before int, text by its bytes, int by its
#   value, a key that is a prefix of another before it); `Tables` is an `OrderedMap[Rows]`.
# - A statement's parameters are komira's `PgValue`, which carries its own type: a `bigint` is an `int8`, a `text` a
#   `text`, a `jsonb` a `jsonb` (its compact text), a `boolean` a bool, a `text[]` a text array. A `Val.Small` is
#   bound as an `int4`: komira has no `int2` parameter, and the server casts an `int4` to a `smallint` column when
#   it stores it, and the placeholder of a `Val.Small` is written `$n::int4` so that the server takes it as one. A `NULL` has no type of its own, so `Val.param` takes the type of the column it is written to
#   (`Table.upsert` passes it); a `Val.Bytes` is bound as the bytes themselves, which a `String` carries as they are.
# - `Val.Json` holds komira's `JsonValue`, which keeps the order of an object's members; two values are equal when they
#   write the same text with every object's members in key order (`canonical_json`), as two `serde_json::Value`s are
#   equal whatever order the members were read in (a `jsonb` column answers its members in its own order).
# - `Table.rows_of` reads komira's `PgRows`, and a cell that is not of the type the table names for it raises a
#   `Fail`, as `row.try_get` raises a `postgres::Error` in Rust.
# - `ToSql` for `Val` is `Val.param`; `Stmt.refs` has no counterpart (the parameters are already `PgValue`s).
# =============================================================================

from db_postgres.wire.pg_types import (
    OID_BOOL,
    OID_INT8,
    OID_JSONB,
    OID_TEXT,
    OID_TEXT_ARRAY,
    PgRows,
    PgValue,
)
from json import JsonValue

from hostkeeper_coordinator_store._debug import debug_list, debug_str
from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet, key_less
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.releases import canonical_json
from hostkeeper_coordinator_store.session import int8_at, text_at


# =============================================================================
# Column types.
# =============================================================================


struct Ty(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The type of a column (`Ty`)."""

    var _index: Int

    def __init__(out self, index: Int):
        self._index = index

    comptime TEXT = Ty(0)
    comptime INT = Ty(1)
    comptime BOOL = Ty(2)
    comptime JSON = Ty(3)
    comptime TEXTS = Ty(4)

    def oid(self) -> UInt32:
        """The type of a `NULL` written to a column of this type."""
        if self == Self.INT:
            return OID_INT8
        if self == Self.BOOL:
            return OID_BOOL
        if self == Self.JSON:
            return OID_JSONB
        if self == Self.TEXTS:
            return OID_TEXT_ARRAY
        return OID_TEXT

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        if self == Self.INT:
            writer.write("Int")
        elif self == Self.BOOL:
            writer.write("Bool")
        elif self == Self.JSON:
            writer.write("Json")
        elif self == Self.TEXTS:
            writer.write("Texts")
        else:
            writer.write("Text")


struct KeyTy(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The type of a column of a primary key (`KeyTy`)."""

    var _index: Int

    def __init__(out self, index: Int):
        self._index = index

    comptime TEXT = KeyTy(0)
    comptime INT = KeyTy(1)

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Int" if self == Self.INT else "Text")


@fieldwise_init
struct Col(Copyable, Movable):
    """A column that is not part of the key: its name and type."""

    var name: String
    var ty: Ty


@fieldwise_init
struct KeyCol(Copyable, Movable):
    """A column of the primary key: its name and type."""

    var name: String
    var ty: KeyTy


# =============================================================================
# Val and KeyVal.
# =============================================================================


struct Val(Copyable, Equatable, Movable, Writable):
    """One value of a column (`Val`): the kind says which field holds it, and every other field is at its default, so
    two values are equal when their kinds and the fields of the kind are."""

    comptime NULL: UInt8 = 0
    """SQL `NULL`."""
    comptime TEXT: UInt8 = 1
    """`text`: `text_value`."""
    comptime INT: UInt8 = 2
    """`bigint`: `int_value`."""
    comptime SMALL: UInt8 = 3
    """`smallint`: `int_value`."""
    comptime BOOL: UInt8 = 4
    """`boolean`: `bool_value`."""
    comptime JSON: UInt8 = 5
    """`jsonb`: `json_value`."""
    comptime BYTES: UInt8 = 6
    """`bytea`: `bytes_value`."""
    comptime TEXTS: UInt8 = 7
    """`text[]`: `texts_value`."""

    var kind: UInt8
    var text_value: String
    var int_value: Int64
    var bool_value: Bool
    var json_value: JsonValue
    var bytes_value: List[UInt8]
    var texts_value: List[String]

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.text_value = String()
        self.int_value = 0
        self.bool_value = False
        self.json_value = JsonValue.null()
        self.bytes_value = List[UInt8]()
        self.texts_value = List[String]()

    @staticmethod
    def null() -> Self:
        """`Val::Null`."""
        return Self(Self.NULL)

    @staticmethod
    def text(value: String) -> Self:
        """`Val::Text`."""
        var v = Self(Self.TEXT)
        v.text_value = value.copy()
        return v^

    @staticmethod
    def integer(value: Int64) -> Self:
        """`Val::Int`."""
        var v = Self(Self.INT)
        v.int_value = value
        return v^

    @staticmethod
    def small(value: Int16) -> Self:
        """`Val::Small`."""
        var v = Self(Self.SMALL)
        v.int_value = Int64(value)
        return v^

    @staticmethod
    def boolean(value: Bool) -> Self:
        """`Val::Bool`."""
        var v = Self(Self.BOOL)
        v.bool_value = value
        return v^

    @staticmethod
    def json(value: JsonValue) -> Self:
        """`Val::Json`."""
        var v = Self(Self.JSON)
        v.json_value = value.copy()
        return v^

    @staticmethod
    def bytes(value: List[UInt8]) -> Self:
        """`Val::Bytes`."""
        var v = Self(Self.BYTES)
        v.bytes_value = value.copy()
        return v^

    @staticmethod
    def texts(value: List[String]) -> Self:
        """`Val::Texts`."""
        var v = Self(Self.TEXTS)
        v.texts_value = value.copy()
        return v^

    @staticmethod
    def text_or_null(text: Optional[String]) -> Self:
        """The text, or `NULL` for none."""
        if text:
            return Self.text(text.value())
        return Self.null()

    def as_int(self) -> Optional[Int64]:
        """The integer of a `bigint` value; none for any other kind (a `Small` is not one)."""
        if self.kind == Self.INT:
            return Optional[Int64](self.int_value)
        return Optional[Int64]()

    def param(self, ty: Ty) -> PgValue:
        """The value as a statement's parameter, of the type it carries: `ty` is the type of the column it is written
        to, which a `NULL` takes (komira's `NULL` has a type and `Val.Null` has none)."""
        if self.kind == Self.TEXT:
            return PgValue.text(self.text_value.copy())
        if self.kind == Self.INT:
            return PgValue.int8(self.int_value)
        if self.kind == Self.SMALL:
            return PgValue.int4(Int32(self.int_value))
        if self.kind == Self.BOOL:
            return PgValue(OID_BOOL, False, String("true") if self.bool_value else String("false"))
        if self.kind == Self.JSON:
            return PgValue.jsonb(write_text(self.json_value))
        if self.kind == Self.BYTES:
            return PgValue.bytea(String(unsafe_from_utf8=Span(self.bytes_value)))
        if self.kind == Self.TEXTS:
            return PgValue.text_array(self.texts_value)
        return PgValue.null(ty.oid())

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.TEXT:
            return self.text_value == other.text_value
        if self.kind == Self.INT or self.kind == Self.SMALL:
            return self.int_value == other.int_value
        if self.kind == Self.BOOL:
            return self.bool_value == other.bool_value
        if self.kind == Self.JSON:
            return write_text(canonical_json(self.json_value)) == write_text(canonical_json(other.json_value))
        if self.kind == Self.BYTES:
            return self.bytes_value == other.bytes_value
        if self.kind == Self.TEXTS:
            return self.texts_value == other.texts_value
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the value as Rust's `{:?}` of the variant does."""
        if self.kind == Self.TEXT:
            writer.write("Text(", debug_str(self.text_value), ")")
        elif self.kind == Self.INT:
            writer.write("Int(", self.int_value, ")")
        elif self.kind == Self.SMALL:
            writer.write("Small(", self.int_value, ")")
        elif self.kind == Self.BOOL:
            writer.write("Bool(", "true" if self.bool_value else "false", ")")
        elif self.kind == Self.JSON:
            writer.write("Json(", write_text(self.json_value), ")")
        elif self.kind == Self.BYTES:
            writer.write("Bytes(", len(self.bytes_value), " bytes)")
        elif self.kind == Self.TEXTS:
            writer.write("Texts(", debug_list(self.texts_value), ")")
        else:
            writer.write("Null")


struct KeyVal(Copyable, Equatable, Movable, Writable):
    """One value of a primary key (`KeyVal`): text or a `bigint`. They order as Rust's derived `Ord` does: every text
    before every integer, texts by their bytes, integers by their value."""

    comptime TEXT: UInt8 = 0
    """`text`: `text_value`."""
    comptime INT: UInt8 = 1
    """`bigint`: `int_value`."""

    var kind: UInt8
    var text_value: String
    var int_value: Int64

    def __init__(out self, kind: UInt8, var text_value: String, int_value: Int64):
        self.kind = kind
        self.text_value = text_value^
        self.int_value = int_value

    @staticmethod
    def text(value: String) -> Self:
        """`KeyVal::Text`."""
        return Self(Self.TEXT, value.copy(), 0)

    @staticmethod
    def integer(value: Int64) -> Self:
        """`KeyVal::Int`."""
        return Self(Self.INT, String(), value)

    def as_text(self) -> Optional[String]:
        """The text of a `text` key; none for an integer."""
        if self.kind == Self.TEXT:
            return Optional[String](self.text_value.copy())
        return Optional[String]()

    def param(self) -> PgValue:
        """The key as a statement's parameter (`Val::from(&KeyVal)`, then bound): a `text`, or an `int8`."""
        if self.kind == Self.TEXT:
            return PgValue.text(self.text_value.copy())
        return PgValue.int8(self.int_value)

    def to_val(self) -> Val:
        """`Val::from(&KeyVal)`: the same text or integer as a value."""
        if self.kind == Self.TEXT:
            return Val.text(self.text_value)
        return Val.integer(self.int_value)

    def compare(self, other: Self) -> Int:
        """`-1`, `0` or `1`: how `self` orders against `other`."""
        if self.kind != other.kind:
            return -1 if self.kind < other.kind else 1
        if self.kind == Self.TEXT:
            if self.text_value == other.text_value:
                return 0
            return -1 if key_less(self.text_value, other.text_value) else 1
        if self.int_value == other.int_value:
            return 0
        return -1 if self.int_value < other.int_value else 1

    def __eq__(self, other: Self) -> Bool:
        return self.compare(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the key as Rust's `{:?}` of the variant does."""
        if self.kind == Self.TEXT:
            writer.write("Text(", debug_str(self.text_value), ")")
        else:
            writer.write("Int(", self.int_value, ")")


def compare_keys(a: List[KeyVal], b: List[KeyVal]) -> Int:
    """`-1`, `0` or `1`: how the key `a` orders against `b` (`Vec<KeyVal>`'s `Ord`: part by part, the shorter first
    when it is a prefix)."""
    var n = len(a)
    if len(b) < n:
        n = len(b)
    for i in range(n):
        var c = a[i].compare(b[i])
        if c != 0:
            return c
    if len(a) == len(b):
        return 0
    return -1 if len(a) < len(b) else 1



# =============================================================================
# Rows and Tables.
# =============================================================================


struct Rows(Copyable, Equatable, Movable, Sized):
    """The rows of one table: the values of the columns past the key, by the key, in the order of the keys (a
    `BTreeMap<Vec<KeyVal>, Vec<Val>>`)."""

    var _keys: List[List[KeyVal]]
    var _values: List[List[Val]]

    def __init__(out self):
        self._keys = List[List[KeyVal]]()
        self._values = List[List[Val]]()

    def __len__(self) -> Int:
        return len(self._keys)

    def _lower_bound(self, key: List[KeyVal]) -> Int:
        """The position of the first key that does not order before `key`."""
        var low = 0
        var high = len(self._keys)
        while low < high:
            var middle = (low + high) // 2
            if compare_keys(self._keys[middle], key) < 0:
                low = middle + 1
            else:
                high = middle
        return low

    def find(self, key: List[KeyVal]) -> Int:
        """The position of `key`, or `-1` when no row has it."""
        var at = self._lower_bound(key)
        if at < len(self._keys) and compare_keys(self._keys[at], key) == 0:
            return at
        return -1

    def contains(self, key: List[KeyVal]) -> Bool:
        """Whether a row has the key `key`."""
        return self.find(key) >= 0

    def get(self, key: List[KeyVal]) -> Optional[List[Val]]:
        """The values of the row `key`, a copy, or none."""
        var at = self.find(key)
        if at < 0:
            return Optional[List[Val]]()
        return Optional[List[Val]](self._values[at].copy())

    def insert(mut self, var key: List[KeyVal], var values: List[Val]) -> Optional[List[Val]]:
        """Writes the row `key`, answering the values it had."""
        var at = self._lower_bound(key)
        if at < len(self._keys) and compare_keys(self._keys[at], key) == 0:
            var old = self._values[at].copy()
            self._values[at] = values^
            return Optional[List[Val]](old^)
        self._keys.insert(at, key^)
        self._values.insert(at, values^)
        return Optional[List[Val]]()

    def remove(mut self, key: List[KeyVal]) -> Optional[List[Val]]:
        """Removes the row `key`, answering the values it had."""
        var at = self.find(key)
        if at < 0:
            return Optional[List[Val]]()
        var old = self._values[at].copy()
        _ = self._keys.pop(at)
        _ = self._values.pop(at)
        return Optional[List[Val]](old^)

    def key_at(self, i: Int) -> List[KeyVal]:
        """The key of the `i`-th row in key order."""
        return self._keys[i].copy()

    def value_at(self, i: Int) -> List[Val]:
        """The values of the `i`-th row in key order."""
        return self._values[i].copy()

    def __eq__(self, other: Self) -> Bool:
        return self._keys == other._keys and self._values == other._values

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


comptime Tables = OrderedMap[Rows]
"""The rows of a part's tables, by table name (`Tables`)."""


def rows_in(tables: Tables, name: String) -> Rows:
    """The rows of table `name`: none when `tables` has no such table (the empty rows)."""
    var found = tables.get(name)
    if found:
        return found.take()
    return Rows()


def _same_values(a: Optional[List[Val]], b: Optional[List[Val]]) -> Bool:
    """`Option<&Vec<Val>>`'s equality: both none, or both some and equal."""
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


# =============================================================================
# Statements and tables.
# =============================================================================


def _join(items: List[String], separator: String) -> String:
    """`items` joined by `separator`."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += separator
        out += items[i]
    return out^


@fieldwise_init
struct Stmt(Copyable, Movable, Writable):
    """One statement and its parameters, each of the type of the column it is bound to."""

    var sql: String
    var params: List[PgValue]

    def write_to(self, mut writer: Some[Writer]):
        """The SQL, then the parameters as `describe_param` writes them."""
        writer.write(self.sql, " ", debug_list(self.described()))

    def described(self) -> List[String]:
        """The parameters as `describe_param` writes them, in order."""
        var out = List[String]()
        for p in self.params:
            out.append(describe_param(p))
        return out^


def describe_param(p: PgValue) -> String:
    """A parameter as `<oid>:<text>` (komira's type number and canonical text), or `NULL:<oid>`."""
    if p.is_null:
        return String("NULL:") + String(p.oid)
    return String(p.oid) + ":" + p.as_text()


struct Table(Copyable, Movable):
    """A table: its name, the columns of its primary key, and its other columns, each in order."""

    var name: String
    var keys: List[KeyCol]
    var values: List[Col]

    def __init__(out self, name: String, var keys: List[KeyCol], var values: List[Col]):
        self.name = name.copy()
        self.keys = keys^
        self.values = values^

    def key_names(self) -> List[String]:
        """The names of the key columns, in order."""
        var out = List[String]()
        for k in self.keys:
            out.append(k.name.copy())
        return out^

    def value_names(self) -> List[String]:
        """The names of the other columns, in order."""
        var out = List[String]()
        for v in self.values:
            out.append(v.name.copy())
        return out^

    def all_names(self) -> List[String]:
        """The names of every column: the key's, then the others'."""
        var out = self.key_names()
        out.extend(self.value_names())
        return out^

    def select(self) -> String:
        """`SELECT` of every column, in key order."""
        return (
            String("SELECT ")
            + _join(self.all_names(), ", ")
            + " FROM "
            + self.name
            + " ORDER BY "
            + _join(self.key_names(), ", ")
        )

    def upsert(self, key: List[KeyVal], values: List[Val]) -> Stmt:
        """The statement that writes the row `key`, `values` over any row of that key."""
        var all = self.all_names()
        var places = List[String]()
        for n in range(1, len(all) + 1):
            # A `smallint` is bound as an `int4` (komira has no `int2`), so its placeholder says so: the server would
            # otherwise take the parameter as the column's own type and refuse the `int4`'s bytes.
            var small = n > len(key) and n - len(key) - 1 < len(values) and values[n - len(key) - 1].kind == Val.SMALL
            places.append(String("$") + String(n) + (String("::int4") if small else String()))
        var rest = self.value_names()
        var on_conflict = String("DO NOTHING")
        if len(rest) > 0:
            var sets = List[String]()
            for c in rest:
                sets.append(c + " = EXCLUDED." + c)
            on_conflict = String("DO UPDATE SET ") + _join(sets, ", ")
        var params = List[PgValue]()
        for k in key:
            params.append(k.param())
        for i in range(len(values)):
            # A value past the table's columns has no column to type a NULL by: it is bound as a text.
            var ty = Ty.TEXT
            if i < len(self.values):
                ty = self.values[i].ty
            params.append(values[i].param(ty))
        return Stmt(
            String("INSERT INTO ")
            + self.name
            + " ("
            + _join(all, ", ")
            + ") VALUES ("
            + _join(places, ", ")
            + ") ON CONFLICT ("
            + _join(self.key_names(), ", ")
            + ") "
            + on_conflict,
            params^,
        )

    def delete(self, key: List[KeyVal]) -> Stmt:
        """The statement that deletes the row `key`."""
        var conditions = List[String]()
        var names = self.key_names()
        for n in range(len(names)):
            conditions.append(names[n] + " = $" + String(n + 1))
        var params = List[PgValue]()
        for k in key:
            params.append(k.param())
        return Stmt(
            String("DELETE FROM ") + self.name + " WHERE " + _join(conditions, " AND "),
            params^,
        )

    def rows_of(self, rows: PgRows) raises Fail -> Rows:
        """The rows `rows` read by `select`.

        Raises `Fail`: a column's value is not of the type the table names for it."""
        var out = Rows()
        for r in range(rows.__len__()):
            var key = List[KeyVal]()
            for i in range(len(self.keys)):
                if self.keys[i].ty == KeyTy.TEXT:
                    key.append(KeyVal.text(text_at(rows, r, i)))
                else:
                    key.append(KeyVal.integer(int8_at(rows, r, i)))
            var values = List[Val]()
            for i in range(len(self.values)):
                values.append(_read(rows, r, len(self.keys) + i, self.values[i].ty))
            _ = out.insert(key^, values^)
        return out^


# =============================================================================
# Reading a column.
# =============================================================================


def _cell_error(what: String, row: Int, col: Int) -> Fail:
    """The store's refusal of a cell that is not what the column's type says."""
    return Fail.refused(
        String("the database answered a cell that is not ") + what + " (row " + String(row) + ", column " + String(col) + ")"
    )


def null_at(rows: PgRows, row: Int, col: Int) raises Fail -> Bool:
    """Whether the cell of `rows` is `NULL`; a cell that is not there is refused."""
    try:
        return rows.row(row).is_null(col)
    except:
        raise _cell_error("there", row, col)


def _read(rows: PgRows, row: Int, col: Int, ty: Ty) raises Fail -> Val:
    """The value of column `col` of row `row` of `rows`, of type `ty`."""
    if null_at(rows, row, col):
        return Val.null()
    if ty == Ty.INT:
        return Val.integer(int8_at(rows, row, col))
    if ty == Ty.BOOL:
        try:
            return Val.boolean(rows.row(row).get_bool(col))
        except:
            raise _cell_error("a boolean", row, col)
    if ty == Ty.JSON:
        var text = String()
        try:
            text = rows.row(row).get_jsonb(col)
        except:
            raise _cell_error("JSON", row, col)
        try:
            return Val.json(parse_document(text))
        except:
            raise _cell_error("JSON", row, col)
    if ty == Ty.TEXTS:
        try:
            return Val.texts(rows.row(row).get_text_array(col))
        except:
            raise _cell_error("a list of texts", row, col)
    return Val.text(text_at(rows, row, col))


# =============================================================================
# Changes.
# =============================================================================


def changes(tables: List[Table], before: Tables, after: Tables) -> List[Stmt]:
    """The statements that take the rows of `tables` from `before` to `after`: in the reverse order of `tables`, every
    row deleted that is gone; then, in their order, every row written that is new or changed. A row a later table refers
    to is so deleted after it and written before it, and a unique value a deleted row held is free before a written row
    takes it."""
    var writes = List[Stmt]()
    var deletes = List[List[Stmt]]()
    for t in range(len(tables)):
        ref table = tables[t]
        var old = rows_in(before, table.name)
        var new = rows_in(after, table.name)
        for i in range(len(new)):
            var key = new.key_at(i)
            var values = new.value_at(i)
            if not _same_values(old.get(key), Optional[List[Val]](values.copy())):
                writes.append(table.upsert(key, values))
        var gone = List[Stmt]()
        for i in range(len(old)):
            var key = old.key_at(i)
            if not new.contains(key):
                gone.append(table.delete(key))
        deletes.append(gone^)
    var out = List[Stmt]()
    for d in range(len(deletes) - 1, -1, -1):
        for s in deletes[d]:
            out.append(s.copy())
    for w in writes:
        out.append(w.copy())
    return out^


def laid_over(memory: Tables, before: Tables, after: Tables) -> Tables:
    """`memory` with the change from `before` to `after` laid over it, row by row: a row the change made takes the
    value it made, unless memory changed that row since `before`, whose newer value stays. What a commit of unknown
    outcome that landed gives memory (section 4.4)."""
    var out = memory.copy()
    var names = OrderedSet()
    for i in range(len(before)):
        _ = names.insert(before.key_at(i))
    for i in range(len(after)):
        _ = names.insert(after.key_at(i))
    for n in range(len(names)):
        var name = names.key_at(n)
        var old = rows_in(before, name)
        var new = rows_in(after, name)
        var rows = rows_in(out, name)
        var keys = List[List[KeyVal]]()
        for i in range(len(old)):
            keys.append(old.key_at(i))
        for i in range(len(new)):
            var key = new.key_at(i)
            if not old.contains(key):
                keys.append(key^)
        for k in keys:
            var was = old.get(k)
            var now = new.get(k)
            if _same_values(was, now) or not _same_values(rows.get(k), was):
                continue
            if now:
                _ = rows.insert(k.copy(), now.take())
            else:
                _ = rows.remove(k)
        _ = out.insert(name, rows^)
    return out^
