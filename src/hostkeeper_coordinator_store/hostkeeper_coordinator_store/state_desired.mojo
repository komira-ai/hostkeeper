# =============================================================================
# state_desired.mojo -- the desired state and the verdicts as the rows of 0001's tables, and back.
# =============================================================================
#
# The port of the desired state's half of crates/hostkeeper-coordinator/src/store/postgres/state.rs (section 3): the
# tables `DESIRED_TABLES` (the desired state's, the releases' (0004), the registry's (0007) and the host groups' (0008)
# last) and `VERDICTS_TABLES`, with the two ways of each part: `desired_rows` and `desired_of`, `verdicts_rows` and
# `verdicts_of`. The operations state's half of state.rs (`OPS`, `ops_rows`, `ops_of`) is not in this module.
#
# The desired state and the verdicts go through the JSON their files hold: the rows are cut from the JSON their writer
# makes (`desired_file.encode`, `Held.to_json`), and a load puts that JSON together again and reads it with the files'
# own strict readers (`desired_file.parse_file`, `verdicts.parse`), so a load is exactly as strict as a start on the
# files. The rows of a part that has its own module are made by it (rows_small.mojo, rows_groups.mojo) and the write
# record's four columns by generations.mojo.
#
# `place` and `int` of state.rs are in at.mojo (`place`, `int_of`), `json_of` and `key_text` in state_json.mojo.
#
# Differences from the Rust code:
# - A table is a function (`DESIRED_TABLE()`), a `Table` holding lists not being a `comptime` value.
# - `verdicts_rows` does not fail: the Rust error is a `serde_json` serialisation failure of a type that serialises.
# - Each column read as JSON is written in key order, as `serde_json::Value` holds it (`canonical_json`).
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import ObjectWriter, parse_document, write_text
from hostkeeper_coordinator_store.at import place
from hostkeeper_coordinator_store.desired import Held
from hostkeeper_coordinator_store.desired_file import encode, parse_file
from hostkeeper_coordinator_store.errors import IoError, StoreError, VerdictsError
from hostkeeper_coordinator_store.generations import columns, records_of
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.releases import canonical_json
from hostkeeper_coordinator_store.rows import Col, KeyCol, KeyTy, KeyVal, Rows, Table, Tables, Ty, Val, rows_in
from hostkeeper_coordinator_store.rows_groups import GROUP_DESIRED, HOST_GROUPS, PACKAGES, groups_of, insert_groups
from hostkeeper_coordinator_store.rows_small import (
    RELEASES,
    REPOSITORIES,
    REPOSITORY_GENERATION,
    releases_of,
    releases_rows,
    repositories_insert,
    repositories_of_tables,
)
from hostkeeper_coordinator_store.state_json import (
    Nested,
    array_of,
    json_of,
    json_or_null,
    key_at,
    key_text,
    member_names,
    member_of,
    push,
    value_at,
)
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld, parse as parse_verdicts


def DESIRED_TABLE() -> Table:
    """The table of the desired state of each service (with the write record's columns of migration 0003)."""
    return Table(
        "desired",
        [KeyCol("service", KeyTy.TEXT)],
        [
            Col("version", Ty.TEXT),
            Col("max_updating", Ty.JSON),
            Col("min_up", Ty.JSON),
            Col("release_digest", Ty.TEXT),
            Col("release_index", Ty.JSON),
            Col("generation", Ty.INT),
            Col("write_id", Ty.TEXT),
            Col("replaced_version", Ty.TEXT),
            Col("replaced_min_up", Ty.JSON),
        ],
    )


def DESIRED_DIGESTS() -> Table:
    """The table of each service's registry of digests, by version."""
    return Table(
        "desired_digests",
        [KeyCol("service", KeyTy.TEXT), KeyCol("version", KeyTy.TEXT)],
        [Col("release", Ty.JSON)],
    )


def DESIRED_TABLES() -> List[Table]:
    """The desired state's tables, the releases' (0004), the registry's (0007) and the host groups' (0008) last."""
    var out = List[Table]()
    out.append(DESIRED_TABLE())
    out.append(DESIRED_DIGESTS())
    out.append(RELEASES())
    out.append(REPOSITORIES())
    out.append(REPOSITORY_GENERATION())
    out.append(HOST_GROUPS())
    out.append(PACKAGES())
    out.append(GROUP_DESIRED())
    return out^


def VERDICT_STANDING() -> Table:
    """The table of the verdict last acknowledged to each host."""
    return Table(
        "verdict_standing",
        [KeyCol("service", KeyTy.TEXT), KeyCol("node_id", KeyTy.TEXT)],
        [Col("report", Ty.JSON)],
    )


def VERDICT_COUNTED() -> Table:
    """The table of the verdicts counted toward an automatic rollback, by position."""
    return Table(
        "verdict_counted",
        [KeyCol("service", KeyTy.TEXT), KeyCol("position", KeyTy.INT)],
        [Col("node_id", Ty.TEXT), Col("report", Ty.JSON)],
    )


def VERDICTS_TABLES() -> List[Table]:
    """The verdicts' tables."""
    var out = List[Table]()
    out.append(VERDICT_STANDING())
    out.append(VERDICT_COUNTED())
    return out^


def _field(entry: JsonValue, name: String) -> JsonValue:
    """The member `name` of `entry` in key order, `null` for none (`remove(name).unwrap_or(Value::Null)`)."""
    return canonical_json(json_or_null(member_of(entry, name)))


def _text_of(value: JsonValue) -> Optional[String]:
    """The text of a JSON string, none for any other value (`Value::as_str`)."""
    if value.is_string():
        return Optional[String](value.text.copy())
    return Optional[String]()


def desired_rows(held: Held) raises StoreError -> Tables:
    """The rows of `held`: cut from the JSON of the desired-state file, as the file's writer makes it.

    Raises `StoreError`'s `IO`: a counter is above `i64::MAX`, which the store refuses."""
    var encoded = encode(held, Optional[String]())
    var value: JsonValue
    try:
        value = parse_document(encoded)
    except e:
        raise StoreError.io(place("desired"), IoError.other(e.text))  # cov: unreachable the file's writer makes JSON
    var desired = Rows()
    var digests = Rows()
    var services = json_or_null(member_of(value, "services"))
    var names = member_names(services)
    for i in range(len(names)):
        var service = names[i]
        var entry = json_or_null(member_of(services, service))
        var registry = _field(entry, "digests")
        for v in range(registry.num_members() if registry.is_object() else 0):
            _ = digests.insert(
                [KeyVal.text(service), KeyVal.text(key_at(registry, v))], [Val.json(canonical_json(value_at(registry, v)))]
            )
        var version = _text_of(_field(entry, "version"))
        var digest = _text_of(_field(entry, "release_digest"))
        var index = _field(entry, "release_index")
        var row = List[Val]()
        row.append(Val.text_or_null(version^))
        row.append(Val.json(_field(entry, "max_updating")))
        row.append(Val.json(_field(entry, "min_up")))
        row.append(Val.text_or_null(digest^))
        if index.is_null():
            row.append(Val.null())
        else:
            row.append(Val.json(index^))
        var write_record = columns(held.records.get(service))
        for c in range(len(write_record)):
            row.append(write_record[c].copy())
        _ = desired.insert([KeyVal.text(service)], row^)
    var tables = Tables()
    _ = tables.insert(DESIRED_TABLE().name, desired^)
    _ = tables.insert(DESIRED_DIGESTS().name, digests^)
    _ = tables.insert(RELEASES().name, releases_rows(held.releases))
    repositories_insert(held.repositories, tables)
    insert_groups(held.host_groups, tables)
    return tables^


def desired_of(tables: Tables) raises StoreError -> Held:
    """The desired state the rows `tables` hold, read as the desired-state file's reader reads it.

    Raises `StoreError.INVALID`: a row holds what the reader refuses, the service named."""
    var services = Nested()
    var names = List[String]()
    names.append("version")
    names.append("max_updating")
    names.append("min_up")
    names.append("release_digest")
    names.append("release_index")
    var desired = rows_in(tables, DESIRED_TABLE().name)
    for r in range(len(desired)):
        var service = key_text(desired.key_at(r), 0)
        var values = desired.value_at(r)
        _ = services.touch(service)
        for i in range(min(len(names), len(values))):
            var found = json_of(values[i])
            if found:
                services.put(service, names[i], found.take())
    var digests = Nested()
    var rows = rows_in(tables, DESIRED_DIGESTS().name)
    for r in range(len(rows)):
        var key = rows.key_at(r)
        var values = rows.value_at(r)
        var release = JsonValue.null()
        if len(values) > 0:
            release = json_or_null(json_of(values[0]))
        digests.put(key_text(key, 0), key_text(key, 1), release^)
    var registries = digests.build()
    for i in range(registries.num_members()):
        services.put(key_at(registries, i), "digests", value_at(registries, i))
    var file = ObjectWriter(False)
    file.put("services", services.build())
    var held: Held
    try:
        held = parse_file(write_text(file^.build()), Optional[String]())
    except e:
        raise StoreError.invalid_state(place("desired"), e)
    held.records = records_of(desired)
    held.releases = releases_of(rows_in(tables, RELEASES().name))
    held.repositories = repositories_of_tables(tables)
    held.host_groups = groups_of(tables)
    return held^


def verdicts_rows(held: VerdictsHeld) -> Tables:
    """The rows of the verdicts `held`: cut from the JSON of the verdicts file."""
    var standing = Rows()
    var counted = Rows()
    var services = json_or_null(member_of(held.to_json(), "services"))
    var names = member_names(services)
    for i in range(len(names)):
        var service = names[i]
        var kept = json_or_null(member_of(services, service))
        var map = json_or_null(member_of(kept, "standing"))
        var hosts = member_names(map)
        for h in range(len(hosts)):
            _ = standing.insert(
                [KeyVal.text(service), KeyVal.text(hosts[h])],
                [Val.json(canonical_json(json_or_null(member_of(map, hosts[h]))))],
            )
        var list = array_of(member_of(kept, "counted"))
        for position in range(len(list)):
            var node = Optional[String]()
            var found = member_of(list[position], "node_id")
            if found:
                node = _text_of(found.value())
            var values = List[Val]()
            values.append(Val.text_or_null(node^))
            values.append(Val.json(canonical_json(json_or_null(member_of(list[position], "report")))))
            _ = counted.insert([KeyVal.text(service), KeyVal.integer(Int64(position))], values^)
    var tables = Tables()
    _ = tables.insert(VERDICT_STANDING().name, standing^)
    _ = tables.insert(VERDICT_COUNTED().name, counted^)
    return tables^


def verdicts_of(tables: Tables) raises VerdictsError -> VerdictsHeld:
    """The verdicts the rows `tables` hold, read as the verdicts' file reader reads them.

    Raises `VerdictsError.INVALID`: a row holds what the reader refuses."""
    var standing = Nested()
    var rows = rows_in(tables, VERDICT_STANDING().name)
    for r in range(len(rows)):
        var key = rows.key_at(r)
        var values = rows.value_at(r)
        var report = JsonValue.null()
        if len(values) > 0:
            report = json_or_null(json_of(values[0]))
        standing.put(key_text(key, 0), key_text(key, 1), report^)
    var lists = OrderedMap[Int]()
    var counted = List[JsonValue]()
    var rows_counted = rows_in(tables, VERDICT_COUNTED().name)
    for r in range(len(rows_counted)):
        var key = rows_counted.key_at(r)
        var values = rows_counted.value_at(r)
        var node = JsonValue.null()
        var report = JsonValue.null()
        if len(values) > 0:
            node = json_or_null(json_of(values[0]))
        if len(values) > 1:
            report = json_or_null(json_of(values[1]))
        var service = key_text(key, 0)
        var at = lists.get(service)
        if not at:
            _ = lists.insert(service, len(counted))
            counted.append(JsonValue.empty_array())
            at = Optional[Int](len(counted) - 1)
        var one = ObjectWriter(True)
        one.put("node_id", node^)
        one.put("report", report^)
        push(counted[at.value()], one^.build())
    var services = Nested()
    var maps = standing.build()
    for i in range(maps.num_members()):
        services.put(key_at(maps, i), "standing", value_at(maps, i))
    for i in range(len(lists)):
        services.put(lists.key_at(i), "counted", counted[lists.value_at(i)].copy())
    var file = ObjectWriter(False)
    file.put("services", services.build())
    return parse_verdicts(place("verdicts"), write_text(file^.build()))
