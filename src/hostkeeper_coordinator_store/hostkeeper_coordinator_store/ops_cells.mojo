# =============================================================================
# ops_cells.mojo -- the `jsonb` cells of the operations state's tables: a value of the code written to one, and one
# read back.
# =============================================================================
#
# The port of the `json` helper of crates/hostkeeper-coordinator/src/store/postgres/state.rs and groups.rs (a value
# written as the JSON its serde code writes) and of `At::json` of at.rs for the types the operations tables keep in a
# cell: a force record, a halt, a list of halt acknowledgements, an update report, the trusted publishers. Each reader
# reads the cell as a `serde_json::Value` (`strict` false) and refuses what it cannot read with the reader's words,
# naming the row (`At`'s `no`).
# =============================================================================

from json import JsonValue
from hostkeeper_wire.wire import UpdateResult

from hostkeeper_coordinator_store._json import json_array, read_array
from hostkeeper_coordinator_store.at import At
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.force import ForceRecord
from hostkeeper_coordinator_store.halts import Halt, HaltAck, acks_to_json
from hostkeeper_coordinator_store.rows import Val
from hostkeeper_coordinator_store.trusted_publishers import TrustedPublisher


def report_val(report: Optional[UpdateResult]) -> Val:
    """A report as a `jsonb` cell, `NULL` for none."""
    if report:
        return Val.json(report.value().to_json())
    return Val.null()


def force_val(force: Optional[ForceRecord]) -> Val:
    """A force record as a `jsonb` cell, `NULL` for none."""
    if force:
        return Val.json(force.value().to_json())
    return Val.null()


def halt_val(halt: Optional[Halt]) -> Val:
    """A halt as a `jsonb` cell, `NULL` for none."""
    if halt:
        return Val.json(halt.value().to_json())
    return Val.null()


def acks_val(acks: List[HaltAck]) -> Val:
    """A list of halt acknowledgements as a `jsonb` cell, `NULL` for an empty one."""
    if len(acks) == 0:
        return Val.null()
    return Val.json(acks_to_json(acks))


def publishers_val(publishers: Optional[List[TrustedPublisher]]) -> Val:
    """The trusted publishers as a `jsonb` array, `NULL` for none: an empty list is not none."""
    if not publishers:
        return Val.null()
    var items = List[JsonValue]()
    for one in publishers.value():
        items.append(one.to_json())
    return Val.json(json_array(items^))


def report_at(at: At, i: Int) raises OpsError -> Optional[UpdateResult]:
    """The update report of column `i`, none for `NULL`."""
    var found = at.json(i)
    if not found:
        return Optional[UpdateResult]()
    try:
        return Optional[UpdateResult](UpdateResult.from_json(found.take(), False))
    except e:
        raise at.no(String(e))


def force_at(at: At, i: Int) raises OpsError -> Optional[ForceRecord]:
    """The force record of column `i`, none for `NULL`."""
    var found = at.json(i)
    if not found:
        return Optional[ForceRecord]()
    try:
        return Optional[ForceRecord](ForceRecord.from_json(found.take(), False))
    except e:
        raise at.no(e.text)


def halt_at(at: At, i: Int) raises OpsError -> Optional[Halt]:
    """The halt of column `i`, none for `NULL`."""
    var found = at.json(i)
    if not found:
        return Optional[Halt]()
    try:
        return Optional[Halt](Halt.from_json(found.take(), False))
    except e:
        raise at.no(e.text)


def acks_at(at: At, i: Int) raises OpsError -> List[HaltAck]:
    """The halt acknowledgements of column `i`, none (an empty list) for `NULL`."""
    var out = List[HaltAck]()
    var found = at.json(i)
    if not found:
        return out^
    try:
        for item in read_array(found.take()):
            out.append(HaltAck.from_json(item, False))
    except e:
        raise at.no(e.text)
    return out^


def publishers_at(at: At, i: Int) raises OpsError -> Optional[List[TrustedPublisher]]:
    """The trusted publishers of column `i`, none for `NULL`."""
    var found = at.json(i)
    if not found:
        return Optional[List[TrustedPublisher]]()
    var out = List[TrustedPublisher]()
    try:
        for item in read_array(found.take()):
            out.append(TrustedPublisher.from_json(item, False))
    except e:
        raise at.no(e.text)
    return Optional[List[TrustedPublisher]](out^)
