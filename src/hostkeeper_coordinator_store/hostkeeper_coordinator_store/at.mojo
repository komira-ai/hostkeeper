# =============================================================================
# at.mojo -- the reader of one row of the operations state's tables at load, and the two helpers every row module uses.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/at.rs (`At`: its columns read by their kind, a value that
# is not what the column holds refused, naming the table and the key), and of `place` and `int` of `state.rs`, which
# `at.rs` and `generations.rs` use: `place` is where an error says a table is, `int` turns a counter into a `bigint`.
#
# Differences from the Rust code:
# - `At.json[T]` read a `serde_json::Value` into a `T` (`from_value`); here `json` answers the `JsonValue`, and the
#   caller reads it with its own reader and refuses an error by `At.no(why)` (`why` the reader's text), which is
#   what `map_err(|e| self.no(e))` does.
# - `At` holds copies of its key and values (a Mojo `At` cannot borrow a list into a field).
# =============================================================================

from json import JsonValue
from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store.errors import IoError, OpsError, StoreError
from hostkeeper_coordinator_store.rows import KeyVal, Val


def place(table: String) -> String:
    """Where an error says table `table` is: `database:<table>` (`state::place`)."""
    return String("database:") + table


def int_of(n: UInt64) raises StoreError -> Int64:
    """A counter of the code as a `bigint` (`state::int`).

    Raises `StoreError`'s `IO`: it is above `i64::MAX`, which the store refuses at the write."""
    if n > UInt64(Int64.max):
        raise StoreError.io(
            place("counter"),
            IoError.other(String(n) + " is above the largest counter the database keeps"),
        )
    return Int64(n)


def refused(table: String, key: List[KeyVal], why: String) -> OpsError:
    """How one row of the operations state's tables is refused at load: `the row <key parts joined by />: <why>`."""
    var parts = List[String]()
    for k in key:
        if k.kind == KeyVal.TEXT:
            parts.append(k.text_value.copy())
        else:
            parts.append(String(k.int_value))
    var joined = String()
    for i in range(len(parts)):
        if i > 0:
            joined += "/"
        joined += parts[i]
    return OpsError.invalid(place(table), String("the row ") + joined + ": " + why)


struct At(Copyable, Movable):
    """The reader of one row of the operations state: its table, its key and its values."""

    var table: String
    var key_parts: List[KeyVal]
    var values: List[Val]

    def __init__(out self, table: String, key: List[KeyVal], values: List[Val]):
        self.table = table.copy()
        self.key_parts = key.copy()
        self.values = values.copy()

    def no(self, why: String) -> OpsError:
        """The refusal of this row for `why`."""
        return refused(self.table, self.key_parts, why)

    def key(self, i: Int) raises OpsError -> String:
        """The text of key column `i`."""
        if i < len(self.key_parts) and self.key_parts[i].kind == KeyVal.TEXT:
            return self.key_parts[i].text_value.copy()
        raise self.no("a key column is not text")

    def text(self, i: Int) raises OpsError -> Optional[String]:
        """The text of column `i`, none for `NULL` or a column that is not there."""
        if i < len(self.values):
            if self.values[i].kind == Val.TEXT:
                return Optional[String](self.values[i].text_value.copy())
            if self.values[i].kind != Val.NULL:
                raise self.no("a column is not text")
        return Optional[String]()

    def required(self, i: Int) raises OpsError -> String:
        """The text of column `i`, which must not be empty."""
        var found = self.text(i)
        if not found:
            raise self.no("a column that is required is empty")
        return found.take()

    def version(self, i: Int) raises OpsError -> Optional[Version]:
        """Column `i` as a version, none for an empty column."""
        var found = self.text(i)
        if not found:
            return Optional[Version]()
        try:
            return Optional[Version](Version.parse(found.take()))
        except e:
            raise self.no(String(e))

    def count(self, i: Int) raises OpsError -> UInt64:
        """Column `i` as a counter: a `bigint` that is not negative."""
        if i < len(self.values) and self.values[i].kind == Val.INT:
            var n = self.values[i].int_value
            if n < 0:
                raise self.no("a counter is negative")
            return UInt64(n)
        raise self.no("a counter is not a number")

    def position(self, i: Int) raises OpsError -> Int64:
        """Column `i` as a `bigint`."""
        if i < len(self.values) and self.values[i].kind == Val.INT:
            return self.values[i].int_value
        raise self.no("a position is not a number")

    def json(self, i: Int) raises OpsError -> Optional[JsonValue]:
        """The JSON of column `i`, none for `NULL` or a column that is not there."""
        if i < len(self.values):
            if self.values[i].kind == Val.JSON:
                return Optional[JsonValue](self.values[i].json_value.copy())
            if self.values[i].kind != Val.NULL:
                raise self.no("a column is not JSON")
        return Optional[JsonValue]()
