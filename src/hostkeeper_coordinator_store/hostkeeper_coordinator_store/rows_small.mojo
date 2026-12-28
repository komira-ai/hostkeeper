# =============================================================================
# rows_small.mojo -- the accounts, the layout, the releases and the repositories as the rows of their tables, and back.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/accounts.rs, layout.rs, releases.rs and repositories.rs:
#
# - accounts: `users` and `api_tokens` (migration 0010), one row per user and per token, keyed by name, holding the
#   record as the `jsonb` the accounts file holds for it, without the name.
# - layout: `lab_cluster`, `lab_rows`, `lab_racks` (0015), `lab_devices` (0016), `lab_sleds` and `lab_sled_items` (0017):
#   a row for the name and one per row, rack, device, sled and subject on a sled, keyed by id (a subject by its key),
#   holding the record as the layout file holds it, without the key. `lab_placements` is not read.
# - releases: `releases` (0004), one row per service and version, its targets as the `jsonb` the releases file holds and
#   the digest of its release index, `NULL` for none.
# - repositories: `repositories` and `repository_generation` (0007), one row per repository and one row, `id` 1, holding
#   the registry's generation.
#
# A database that holds no row holds an empty value of each; a load reads every row through the file's reader, so it is
# as strict as a start on the files, and refuses what breaks a rule of the type, naming the table.
#
# Differences from the Rust code:
# - A table is a function (`USERS()`), a `Table` holding lists not being a `comptime` value; the Rust `TABLES` of
#   accounts and layout are `ACCOUNTS_TABLES()` and `LAYOUT_TABLES()`.
# - `rows` and `of` of each part are `<part>_rows` and `<part>_of` (`repositories_rows`, `repositories_insert`,
#   `repositories_of_tables` and `repositories_of` for the registry); the two row sets of a registry are a
#   `RepositoryRows`.
# - `releases::of_by`, which reads each release's lists by a descriptor of a release before (the tests of rule B8), is not
#   ported: a release here keeps its canonical JSON and is judged against this build's schema alone.
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import ObjectWriter
from hostkeeper_coordinator_store.accounts import Accounts, Record as AccountRecord
from hostkeeper_coordinator_store.at import int_of, place
from hostkeeper_coordinator_store.errors import DesiredError, StoreError
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout, Record, Records
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.releases import Books, Release, canonical_json
from hostkeeper_coordinator_store.repositories import Kept, Registry
from hostkeeper_coordinator_store.rows import Col, KeyCol, KeyTy, KeyVal, Rows, Table, Tables, Ty, Val, rows_in
from hostkeeper_coordinator_store.state_json import json_of, json_or_null, key_text


def _record_table(name: String, key: String) -> Table:
    """A table of one text key and one `jsonb` column `record`."""
    return Table(name, [KeyCol(key, KeyTy.TEXT)], [Col("record", Ty.JSON)])


# =============================================================================
# Accounts.
# =============================================================================


def USERS() -> Table:
    """The table of the users."""
    return _record_table("users", "name")


def API_TOKENS() -> Table:
    """The table of the API tokens."""
    return _record_table("api_tokens", "name")


def ACCOUNTS_TABLES() -> List[Table]:
    """The accounts' tables."""
    var out = List[Table]()
    out.append(USERS())
    out.append(API_TOKENS())
    return out^


def accounts_rows(accounts: Accounts) -> Tables:
    """The rows of `accounts`, under the tables' names."""
    var users = Rows()
    for user in accounts.users():
        _ = users.insert([KeyVal.text(user.name)], [Val.json(canonical_json(user.to_json()))])
    var tokens = Rows()
    for token in accounts.tokens():
        _ = tokens.insert([KeyVal.text(token.name)], [Val.json(canonical_json(token.to_json()))])
    var tables = Tables()
    _ = tables.insert(USERS().name, users^)
    _ = tables.insert(API_TOKENS().name, tokens^)
    return tables^


def _account_records(rows: Rows) -> List[AccountRecord]:
    var out = List[AccountRecord]()
    for r in range(len(rows)):
        var values = rows.value_at(r)
        var record = JsonValue.null()
        if len(values) > 0:
            record = json_or_null(json_of(values[0]))
        out.append(AccountRecord(key_text(rows.key_at(r), 0), record^))
    return out^


def accounts_of(tables: Tables) raises AccountsError -> Accounts:
    """The accounts `tables` hold; a table they lack reads as empty.

    Raises `AccountsError.INVALID`: a row does not read, or the accounts break a rule of `Accounts`'s `new`."""
    return Accounts.of_records(
        place("accounts"),
        _account_records(rows_in(tables, USERS().name)),
        _account_records(rows_in(tables, API_TOKENS().name)),
    )


# =============================================================================
# Layout.
# =============================================================================


def LAB_ROWS() -> Table:
    """The table of the rows."""
    return _record_table("lab_rows", "id")


def LAB_RACKS() -> Table:
    """The table of the racks."""
    return _record_table("lab_racks", "id")


def LAB_CLUSTER() -> Table:
    """The table of the cluster: one row, `name`, whose record is the cluster's name as a JSON text."""
    return _record_table("lab_cluster", "id")


def LAB_DEVICES() -> Table:
    """The table of the network devices (migration 0016)."""
    return _record_table("lab_devices", "id")


def LAB_SLEDS() -> Table:
    """The table of the sleds (migration 0017)."""
    return _record_table("lab_sleds", "id")


def LAB_SLED_ITEMS() -> Table:
    """The table of the subjects on sleds, by subject key (migration 0017)."""
    return _record_table("lab_sled_items", "subject")


def LAYOUT_TABLES() -> List[Table]:
    """The layout's tables."""
    var out = List[Table]()
    out.append(LAB_CLUSTER())
    out.append(LAB_ROWS())
    out.append(LAB_RACKS())
    out.append(LAB_DEVICES())
    out.append(LAB_SLEDS())
    out.append(LAB_SLED_ITEMS())
    return out^


def _record_row(mut rows: Rows, key: String, var record: JsonValue):
    _ = rows.insert([KeyVal.text(key)], [Val.json(record^)])


def layout_rows(layout: Layout) -> Tables:
    """The rows of `layout`, under the tables' names."""
    var cluster = Rows()
    if layout.name.byte_length() > 0:
        _record_row(cluster, "name", JsonValue.from_string(layout.name.copy()))
    var rows = Rows()
    for row in layout.row_list():
        _record_row(rows, row.id, row.to_json(True))
    var racks = Rows()
    for rack in layout.rack_list():
        _record_row(racks, rack.id, rack.to_json(True))
    var devices = Rows()
    for device in layout.device_list():
        _record_row(devices, device.id, device.to_json(True))
    var sleds = Rows()
    for sled in layout.sled_list():
        _record_row(sleds, sled.id, sled.to_json(True))
    var items = Rows()
    for item in layout.sled_item_list():
        _record_row(items, item.subject.key(), item.to_json(True))
    var tables = Tables()
    _ = tables.insert(LAB_CLUSTER().name, cluster^)
    _ = tables.insert(LAB_ROWS().name, rows^)
    _ = tables.insert(LAB_RACKS().name, racks^)
    _ = tables.insert(LAB_DEVICES().name, devices^)
    _ = tables.insert(LAB_SLEDS().name, sleds^)
    _ = tables.insert(LAB_SLED_ITEMS().name, items^)
    return tables^


def _layout_records(rows: Rows) -> List[Record]:
    var out = List[Record]()
    for r in range(len(rows)):
        var values = rows.value_at(r)
        var record = JsonValue.null()
        if len(values) > 0:
            record = json_or_null(json_of(values[0]))
        out.append(Record(key_text(rows.key_at(r), 0), record))
    return out^


def layout_of(tables: Tables) raises LayoutError -> Layout:
    """The layout `tables` hold; a table they lack reads as empty.

    Raises `LayoutError.STORED`: a row does not read, or the layout breaks a rule of `Layout`'s `build`."""
    var name = String()
    var cluster = _layout_records(rows_in(tables, LAB_CLUSTER().name))
    for i in range(len(cluster)):
        if cluster[i].key == "name":
            if cluster[i].value.is_string():
                name = cluster[i].value.text.copy()
            break
    return Layout.of_records(
        place("lab_layout"),
        name^,
        _layout_records(rows_in(tables, LAB_ROWS().name)),
        _layout_records(rows_in(tables, LAB_RACKS().name)),
        List[Record](),
        Records(
            _layout_records(rows_in(tables, LAB_DEVICES().name)),
            _layout_records(rows_in(tables, LAB_SLEDS().name)),
            _layout_records(rows_in(tables, LAB_SLED_ITEMS().name)),
        ),
    )


# =============================================================================
# Releases.
# =============================================================================


def RELEASES() -> Table:
    """The table of the releases."""
    return Table(
        "releases",
        [KeyCol("service", KeyTy.TEXT), KeyCol("version", KeyTy.TEXT)],
        [Col("targets", Ty.JSON), Col("release_index_digest", Ty.TEXT)],
    )


def releases_rows(books: Books) -> Rows:
    """The rows of `books`: a row for each service and version, its targets and its index digest (`NULL` for none)."""
    var rows = Rows()
    for s in range(len(books)):
        var book = books.value_at(s)
        for v in range(len(book)):
            var release = book.value_at(v)
            var digest = Optional[String]()
            if release.index_digest:
                digest = Optional[String](release.index_digest.value().as_str())
            var values = List[Val]()
            values.append(Val.json(release.targets.copy()))
            values.append(Val.text_or_null(digest^))
            _ = rows.insert([KeyVal.text(books.key_at(s)), KeyVal.text(book.key_at(v))], values^)
    return rows^


def releases_of(rows: Rows) raises StoreError -> Books:
    """The releases the rows `rows` hold, read as the releases file's reader reads a release.

    Raises `StoreError.INVALID`: a row does not read; the error names its service and version."""
    var books = Books()
    for r in range(len(rows)):
        var key = rows.key_at(r)
        var values = rows.value_at(r)
        var service = key_text(key, 0)
        var version = key_text(key, 1)
        # The columns as the releases file holds them: `targets` is never NULL, and a NULL digest is a release set with
        # no index, whose JSON has no digest.
        var targets = JsonValue.null()
        if len(values) > 0:
            targets = json_or_null(json_of(values[0]))
        var stored = ObjectWriter(True)
        stored.put("targets", targets^)
        if len(values) > 1:
            var digest = json_of(values[1])
            if digest:
                stored.put("release_index_digest", digest.take())
        var release: Release
        try:
            release = Release.read(stored^.build())
        except e:
            raise StoreError.invalid_state(
                place("releases"),
                DesiredError.malformed(String("the row ") + service + " " + version + ": " + e.text),
            )
        var book = OrderedMap[Release]()
        var held = books.get(service)
        if held:
            book = held.take()
        _ = book.insert(version, release^)
        _ = books.insert(service, book^)
    return books^


# =============================================================================
# Repositories.
# =============================================================================


def REPOSITORIES() -> Table:
    """The table of the repositories."""
    return _record_table("repositories", "name")


def REPOSITORY_GENERATION() -> Table:
    """The table of the registry's generation: the one row `id` = 1."""
    return Table("repository_generation", [KeyCol("id", KeyTy.INT)], [Col("generation", Ty.INT)])


struct RepositoryRows(Copyable, Movable):
    """The two sets of rows of a registry: its repositories, and its generation."""

    var repositories: Rows
    var generation: Rows

    def __init__(out self, var repositories: Rows, var generation: Rows):
        self.repositories = repositories^
        self.generation = generation^


def repositories_rows(registry: Registry) raises StoreError -> RepositoryRows:
    """The rows of `registry`: its repositories, and its generation unless it is 0.

    Raises `StoreError`'s `IO`: the generation is above `i64::MAX`, which the store refuses."""
    var repositories = Rows()
    for i in range(len(registry.entries)):
        _ = repositories.insert(
            [KeyVal.text(registry.entries.key_at(i))], [Val.json(registry.entries.value_at(i).to_json())]
        )
    var generation = Rows()
    if registry.generation > 0:
        _ = generation.insert([KeyVal.integer(1)], [Val.integer(int_of(registry.generation))])
    return RepositoryRows(repositories^, generation^)


def repositories_insert(registry: Registry, mut tables: Tables) raises StoreError:
    """Puts the rows of `registry` (`repositories_rows`) into `tables`, under the tables' names."""
    var rows = repositories_rows(registry)
    _ = tables.insert(REPOSITORIES().name, rows.repositories.copy())
    _ = tables.insert(REPOSITORY_GENERATION().name, rows.generation.copy())


def repositories_of_tables(tables: Tables) raises StoreError -> Registry:
    """The registry `tables` hold (`repositories_of`); a table they lack reads as empty."""
    return repositories_of(rows_in(tables, REPOSITORIES().name), rows_in(tables, REPOSITORY_GENERATION().name))


def _repositories_refused(why: String) -> StoreError:
    return StoreError.invalid_state(place("repositories"), DesiredError.malformed(why))


def repositories_of(repositories: Rows, generation: Rows) raises StoreError -> Registry:
    """The registry the rows hold, read as the repositories file's reader reads it.

    Raises `StoreError.INVALID`: a row does not read, or the registry breaks a rule of `Registry`'s `new`; the error names
    the repository."""
    var number = UInt64(0)
    var held = generation.get([KeyVal.integer(1)])
    if held and len(held.value()) > 0:
        var first = held.value()[0].copy()
        if first.kind != Val.INT:
            raise _repositories_refused("a generation that is not a number")
        if first.int_value < 0:
            raise _repositories_refused("a negative generation")
        number = UInt64(first.int_value)
    var entries = OrderedMap[Kept]()
    for r in range(len(repositories)):
        var name = key_text(repositories.key_at(r), 0)
        var values = repositories.value_at(r)
        var record = JsonValue.null()
        if len(values) > 0:
            record = json_or_null(json_of(values[0]))
        try:
            _ = entries.insert(name, Kept.from_json(record))
        except e:
            raise _repositories_refused(String("the row ") + name + ": " + e.text)
    try:
        return Registry.new(number, entries^)
    except e:
        raise _repositories_refused(e.text)
