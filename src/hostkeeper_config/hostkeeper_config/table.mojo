# =============================================================================
# table.mojo -- reading a TOML document against the keys it may hold.
# =============================================================================
#
# The port of crates/hostkeeper-config/src/table.rs. Each file is read in two
# passes. `unknown_key` walks the whole document against the keys it may hold
# and finds the first key no table knows, so an unknown key is reported before
# any value is judged. `Fields` then reads each value, naming the dotted key of
# a missing or ill-typed one. Internal to the package: the daemon config reads
# through it. A table's keys are visited in byte order, as Rust's `toml::Table`
# (a sorted map) iterates them.
# =============================================================================

from toml import TomlKind, TomlValue

from hostkeeper_config._text import sorted_strings


struct _Problem(Copyable, Movable, Writable):
    """What is wrong with a document, before it becomes the error of one file."""

    comptime UNKNOWN: Int = 0
    """A key that its table does not know."""
    comptime INVALID: Int = 1
    """A value that is missing or not what it must be."""

    var kind: Int
    """`UNKNOWN` or `INVALID`."""
    var table: String
    """For `UNKNOWN`: the table that holds the key, empty for the top level."""
    var key: String
    """The key; dotted for `INVALID`."""
    var why: String
    """For `INVALID`: what is wrong with the value."""

    def __init__(out self, kind: Int, table: String, key: String, why: String):
        self.kind = kind
        self.table = table.copy()
        self.key = key.copy()
        self.why = why.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.key, " ", self.why)


struct _Shape(Copyable, Movable):
    """The keys a table may hold, and below some of them the keys of the table they hold."""

    var keys: List[String]
    """Every key the table knows."""
    var tables: List[String]
    """The keys among them that hold a table of their own."""
    var below: List[List[String]]
    """For each of `tables`, the keys of that table."""

    def __init__(out self, keys: List[String], tables: List[String], below: List[List[String]]):
        self.keys = keys.copy()
        self.tables = tables.copy()
        self.below = below.copy()


def _dotted(table: String, key: String) -> String:
    """The dotted name of `key` in the table named `table` (empty for the top level)."""
    if table == "":
        return key.copy()
    return table + "." + key


def _contains(items: List[String], key: String) -> Bool:
    """Whether `items` holds `key`."""
    for i in range(len(items)):
        if items[i] == key:
            return True
    return False


def _keys_of(table: TomlValue) -> List[String]:
    """The keys of `table` in byte order."""
    try:
        return sorted_strings(table.keys())
    except:
        return List[String]()


def _value_of(table: TomlValue, key: String) -> TomlValue:
    """A copy of the value of `key` in `table`, which holds it."""
    try:
        return table.get(key).copy()
    except:
        return TomlValue(TomlKind.TABLE)


def _first_unknown(name: String, table: TomlValue, known: List[String]) -> Optional[_Problem]:
    """The first key of `table` (named `name`) that `known` does not list."""
    var keys = _keys_of(table)
    for i in range(len(keys)):
        if not _contains(known, keys[i]):
            return Optional[_Problem](_Problem(_Problem.UNKNOWN, name, keys[i], String()))
    return Optional[_Problem]()


def _unknown_key(table: TomlValue, shape: _Shape) -> Optional[_Problem]:
    """The first key of the top-level `table`, or of a table below it, that `shape` does not list; keys are visited in order, so the answer does not depend on how the file is laid out."""
    var keys = _keys_of(table)
    for i in range(len(keys)):
        var key = keys[i]
        if not _contains(shape.keys, key):
            return Optional[_Problem](_Problem(_Problem.UNKNOWN, String(), key, String()))
        for j in range(len(shape.tables)):
            if shape.tables[j] == key:
                var inner = _value_of(table, key)
                if inner.kind() == TomlKind.TABLE:
                    var problem = _first_unknown(key, inner, shape.below[j])
                    if problem:
                        return problem^
    return Optional[_Problem]()


def _type_str(kind: TomlKind) -> String:
    """The name Rust's `toml` gives the type of a value."""
    if kind == TomlKind.STRING:
        return String("string")
    if kind == TomlKind.INTEGER:
        return String("integer")
    if kind == TomlKind.FLOAT:
        return String("float")
    if kind == TomlKind.BOOLEAN:
        return String("boolean")
    if kind == TomlKind.ARRAY:
        return String("array")
    if kind == TomlKind.TABLE:
        return String("table")
    return String("datetime")


def _article(kind: TomlKind) -> String:
    """`a` or `an`, for the type of a value."""
    if kind == TomlKind.INTEGER or kind == TomlKind.ARRAY:
        return String("an")
    return String("a")


struct _Fields(Copyable, Movable):
    """The values of one table, read by key."""

    var name: String
    """The dotted name of the table, empty for the top level."""
    var table: TomlValue
    """The table."""

    def __init__(out self, name: String, table: TomlValue):
        self.name = name.copy()
        self.table = table.copy()

    def invalid(self, key: String, why: String) -> _Problem:
        """The problem of the value of `key`."""
        return _Problem(_Problem.INVALID, String(), _dotted(self.name, key), why)

    def has(self, key: String) -> Bool:
        """Whether the table holds `key`."""
        return self.table.has(key)

    def _mismatch(self, key: String, value: TomlValue, what: String) -> _Problem:
        return self.invalid(
            key,
            String("is ", _article(value.kind()), " ", _type_str(value.kind()), ", not ", what),
        )

    def _required(self, key: String) raises _Problem -> TomlValue:
        if not self.table.has(key):
            raise self.invalid(key, "is missing")
        return _value_of(self.table, key)

    def string(self, key: String) raises _Problem -> String:
        """The string under `key`."""
        var value = self._required(key)
        try:
            return value.as_string()
        except:
            raise self._mismatch(key, value, "a string")

    def number(self, key: String) raises _Problem -> UInt64:
        """The whole number from 0 up under `key`."""
        var value = self._required(key)
        var number = Int64(-1)
        try:
            number = value.as_int()
        except:
            pass
        if number < 0:
            raise self._mismatch(key, value, "a whole number from 0 up")
        return UInt64(number)

    def number_or(self, key: String, default: UInt64) raises _Problem -> UInt64:
        """`number`, or `default` when the key is absent."""
        if not self.table.has(key):
            return default
        return self.number(key)

    def boolean(self, key: String) raises _Problem -> Bool:
        """The boolean under `key`."""
        var value = self._required(key)
        try:
            return value.as_bool()
        except:
            raise self._mismatch(key, value, "a boolean")

    def strings(self, key: String) raises _Problem -> List[String]:
        """The list of strings under `key`."""
        var value = self._required(key)
        var what = String("a list of strings")
        if value.kind() != TomlKind.ARRAY:
            raise self._mismatch(key, value, what)
        var out = List[String]()
        for i in range(len(value)):
            var item = TomlValue(TomlKind.TABLE)
            try:
                item = value.at(i).copy()
                out.append(item.as_string())
            except:
                raise self._mismatch(key, item, what)
        return out^

    def table_of(self, key: String) raises _Problem -> Optional[TomlValue]:
        """The table under `key`, or nothing when it is absent."""
        if not self.table.has(key):
            return Optional[TomlValue]()
        var value = _value_of(self.table, key)
        if value.kind() != TomlKind.TABLE:
            raise self._mismatch(key, value, "a table")
        return Optional[TomlValue](value^)
