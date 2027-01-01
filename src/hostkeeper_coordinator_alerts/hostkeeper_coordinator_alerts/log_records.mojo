# =============================================================================
# log_records.mojo -- the records the coordinator writes to a host's hardware event log itself.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/log_records.rs (docs/design/host-health-alerts.md, sections 2.1 and 5.2), as opposed to the
# records a daemon reports (`Record.of`): an alert's raising and clearing (source `coordinator`), a capacity found short (source
# `baseline`), a reboot with no clean shutdown (source `shutdown`) and an operator's note (source `operator`); the sources and codes
# of those records, `digest_id`, `cut`, `write_own_records` and `host_records`.
#
# The ids of these records are made by `digest_id` from what the record is about, so two coordinators that write the same record make
# the same id, and the log's conditional insert keeps one. `write_own_records` stamps the records with the host, its machine's serial
# and the time now, and cuts each text to the bound a daemon's record keeps. `host_records` reads a host's whole log back.
#
# An id is in the log and in the database, so it is the Rust's byte for byte: `prefix:` and the first 16 bytes of the SHA-256 of the
# parts joined by NUL, in lower-case hex. The SHA-256 is komira's `crypto`; the tests pin ids the Rust's own test pins.
#
# Differences from the Rust:
# - `write_own_records` and `host_records` are free functions over the fleet's `Core`, the enrollment and the log, as
#   `hardware_calls.mojo`'s are; a failure is a `LogFailure` holding the Rust's text.
# - `cut` is the groups package's (`repository_report.cut`, which the Rust's `repository_push::cut` is), named again here.
# =============================================================================

from crypto import hex_lower_array_32, sha256

from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_fleet.core import Core

from hostkeeper_coordinator_groups.repository_report import cut as _cut
from hostkeeper_coordinator_groups.seams import EnrolledHosts

from hostkeeper_coordinator_alerts.hardware_calls import machine_serial
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog, LogFailure
from hostkeeper_coordinator_alerts.hardware_record import Query, Record
from hostkeeper_coordinator_alerts.health_bounds import MAX_MESSAGE, MAX_RAW, MAX_SUBJECT

comptime SOURCE_COORDINATOR: StaticString = "coordinator"
"""The source of an `alert_raised` and an `alert_cleared` record."""
comptime SOURCE_BASELINE: StaticString = "baseline"
"""The source of a `capacity_short` record."""
comptime SOURCE_SHUTDOWN: StaticString = "shutdown"
"""The source of an `unexpected_reboot` record of a Linux host, from the heartbeat's marker of a clean shutdown."""
comptime SOURCE_OPERATOR: StaticString = "operator"
"""The source of an operator's note."""

comptime CODE_ALERT_RAISED: StaticString = "alert_raised"
"""The code of the record that raises an alert."""
comptime CODE_ALERT_CLEARED: StaticString = "alert_cleared"
"""The code of the record that ends an alert."""
comptime CODE_NOTE: StaticString = "note"
"""The code of an operator's note."""
comptime CODE_CAPACITY_SHORT: StaticString = "capacity_short"
"""The code of a capacity found short of its baseline."""
comptime CODE_UNEXPECTED_REBOOT: StaticString = "unexpected_reboot"
"""The code of a reboot with no clean shutdown."""
comptime CODE_BMC_MISSING: StaticString = "bmc_missing"
"""The code of a BMC that is absent or does not answer (a daemon's record)."""

comptime MAX_HOST_RECORDS: Int = 65_536
"""The most records of one host the coordinator reads at once: its whole log, for every purpose here."""

comptime _DIGEST_HEX: Int = 32
"""How many hex digits of a SHA-256 digest an id keeps: the first 16 bytes."""


def digest_id(prefix: String, parts: List[String]) -> String:
    """`prefix:` and the first 16 bytes of the SHA-256 of `parts` joined by NUL, in lower-case hex: at most 64 bytes for a prefix
    of at most 31 bytes. Deterministic, so two coordinators make the same id."""
    var hashed = List[UInt8]()
    for place in range(len(parts)):
        if place > 0:
            hashed.append(0)
        for b in parts[place].as_bytes():
            hashed.append(b)
    var hex = hex_lower_array_32(sha256(Span(hashed)))
    return prefix + ":" + String(hex[byte=:_DIGEST_HEX])


def cut(text: String, max: Int) -> String:
    """`text` cut to at most `max` bytes at a character boundary."""
    return _cut(text, max)


def write_own_records[
    B: Backend, E: EnrolledHosts, L: HardwareLog
](core: Core[B], enrolled: E, log: L, host: HostId, records: List[Record]) raises LogFailure:
    """Writes `records`, made by the coordinator, to `host`'s log: each gets host_id = `host`, the host's machine serial (as
    `write_hardware_events` finds it; empty when none) and `observed_unix` = this coordinator's time now; its message is cut to
    120 bytes, its raw to 256 and its subject to 32. A record already in the log (the same host and `event_id`) is left as it is.

    Raises `LogFailure`: why the host's serial could not be read or the log could not be written: none of the records is written."""
    if len(records) == 0:
        return
    var serial: String
    try:
        serial = machine_serial(core, enrolled, host)
    except why:
        raise LogFailure(String(why))
    log.write(stamp_own(records, host, serial, core.ops.unix_now()))


def stamp_own(records: List[Record], host: HostId, serial: String, observed: UInt64) -> List[Record]:
    """`records`, made by the coordinator, as the log keeps them: each gets host_id = `host`, `serial` as its machine serial and
    `observed` as its `observed_unix`; its message is cut to 120 bytes, its raw to 256 and its subject to 32."""
    var stamped = List[Record]()
    for i in range(len(records)):
        var record = records[i].copy()
        record.host_id = host.as_str()
        record.machine_serial = serial.copy()
        record.observed_unix = observed
        record.message = cut(record.message, MAX_MESSAGE)
        record.raw = cut(record.raw, MAX_RAW)
        record.subject = cut(record.subject, MAX_SUBJECT)
        stamped.append(record^)
    return stamped^


def host_records[L: HardwareLog](log: L, host: HostId) raises LogFailure -> List[Record]:
    """Every record of `host`'s log, newest first (at most `MAX_HOST_RECORDS`).

    Raises `LogFailure`: why the log could not be read."""
    var query = Query.of_limit(MAX_HOST_RECORDS)
    query.host_id = Optional[String](host.as_str())
    return log.page(query)
