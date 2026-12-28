# =============================================================================
# generations.mojo -- each service's write record as the four columns migration 0003 adds to `desired`, and back.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/generations.rs (`docs/design/coordinator-storage.md`,
# section 3.2): `generation`, `write_id`, `replaced_version` and `replaced_min_up`, after the five columns of `0001`.
#
# A service never written has the default record (generation 0, nothing else), which is what a row written before
# `0003` reads as once it has run: a load reads it as no record, and a commit writes it as those defaults. A load
# parses every value again, as a start on any other table does, and refuses a row whose record does not parse,
# naming the service.
#
# Differences from the Rust code:
# - `columns` answers a `List[Val]` of four (Mojo has no fixed-size array of a non-trivial type); `records_of` answers
#   an `OrderedMap[WriteRecord]` (a `BTreeMap<String, WriteRecord>`).
# - The replaced minimums are read by `RoleLimits.from_json`, whose refusals carry serde's words without line and
#   column.
# - The Rust test of the rows of a whole desired state whose generation is too large needs `state::desired_rows`, which
#   is not in this module.
# =============================================================================

from json import JsonValue

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store.at import int_of, place
from hostkeeper_coordinator_store.errors import DesiredError, MAX_COUNT, StoreError
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.role_limits import RoleLimits
from hostkeeper_coordinator_store.rows import KeyVal, Rows, Val
from hostkeeper_coordinator_store.write_record import Replaced, WriteId, WriteRecord

comptime FIRST: Int = 5
"""Where the columns of `0003` start in a row of `desired`: after the five of `0001`."""


def columns(record: Optional[WriteRecord]) raises StoreError -> List[Val]:
    """The four columns of `record` (the default record for none), in their order: the generation, the write id, the
    replaced version, the replaced minimums.

    Raises `StoreError`'s `IO`: the generation is above `i64::MAX`, which the store refuses."""
    var held = WriteRecord()
    if record:
        held = record.value().copy()
    var version = Val.null()
    var min_up = Val.null()
    if held.replaced:
        var replaced = held.replaced.value().copy()
        version = Val.text(replaced.version.as_str())
        min_up = Val.json(replaced.min_up.to_json())
    var write_id = Val.null()
    if held.write_id:
        write_id = Val.text(held.write_id.value().as_str())
    var out = List[Val]()
    out.append(Val.integer(int_of(held.generation)))
    out.append(write_id^)
    out.append(version^)
    out.append(min_up^)
    return out^


def _refused(service: String, why: String) -> StoreError:
    """The refusal of the row of `service`."""
    return StoreError.invalid_state(
        place("desired"), DesiredError.malformed(String("the row ") + service + ": " + why)
    )


def _min_up_of(value: JsonValue, mut limits: RoleLimits) -> Optional[String]:
    """Reads the replaced minimums of `value` into `limits`, checked as a desired state's are: every key a role name
    and every count within `MAX_COUNT`. Answers the text of why not, or none."""
    try:
        limits = RoleLimits.from_json(value)
    except e:
        return Optional[String](String("its replaced minimums: ") + e.text)
    var unnamed = limits.unnamed_role()
    if unnamed:
        return Optional[String](String("its replaced minimums: ") + debug_str(unnamed.value()) + " is not a role name")
    if limits.over_cap():
        return Optional[String](String("its replaced minimums: a count is over ") + String(MAX_COUNT))
    return Optional[String]()


def _column(values: List[Val], i: Int) -> Val:
    """Column `i` of the four, `NULL` for a row too short to have it."""
    if FIRST + i < len(values):
        return values[FIRST + i].copy()
    return Val.null()


def records_of(rows: Rows) raises StoreError -> OrderedMap[WriteRecord]:
    """The record of each service the rows of `desired` hold; a service at the default record is not listed.

    Raises `StoreError.INVALID`: a row's record does not parse; the error names its service."""
    var out = OrderedMap[WriteRecord]()
    for r in range(len(rows)):
        var key = rows.key_at(r)
        var values = rows.value_at(r)
        var service = String()
        if len(key) > 0 and key[0].kind == KeyVal.TEXT:
            service = key[0].text_value.copy()
        var generation_column = _column(values, 0)
        if generation_column.kind != Val.INT:
            raise _refused(service, "no generation")
        if generation_column.int_value < 0:
            raise _refused(service, "a negative generation")
        var generation = UInt64(generation_column.int_value)

        var write_id = Optional[WriteId]()
        var id_column = _column(values, 1)
        if id_column.kind == Val.TEXT:
            try:
                write_id = Optional[WriteId](WriteId.parse(id_column.text_value))
            except e:
                raise _refused(service, String("its write id: ") + String(e))
        elif id_column.kind != Val.NULL:
            raise _refused(service, "a write id that is not text")

        var replaced = Optional[Replaced]()
        var version_column = _column(values, 2)
        var min_up_column = _column(values, 3)
        if version_column.kind == Val.NULL and min_up_column.kind == Val.NULL:
            pass
        elif version_column.kind == Val.TEXT and min_up_column.kind == Val.JSON:
            var version = Optional[Version]()
            try:
                version = Optional[Version](Version.parse(version_column.text_value))
            except e:
                raise _refused(service, String("its replaced version: ") + String(e))
            var min_up = RoleLimits()
            var why = _min_up_of(min_up_column.json_value, min_up)
            if why:
                raise _refused(service, why.value())
            replaced = Optional[Replaced](Replaced(version.take(), min_up^))
        else:
            raise _refused(service, "a replaced version without its minimums, or minimums alone")

        var record = WriteRecord(generation, replaced^, write_id^)
        if record != WriteRecord():
            _ = out.insert(service, record^)
    return out^
