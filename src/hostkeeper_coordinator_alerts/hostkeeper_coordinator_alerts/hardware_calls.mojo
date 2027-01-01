# =============================================================================
# hardware_calls.mojo -- the calls over the hardware event log: `Hardware.Log`, the write of a host's records, and the machine's serial.
# =============================================================================
#
# Ports the `impl Coordinator` of crates/hostkeeper-coordinator/src/hardware_log.rs: `hardware_log` (the operator's call that lists
# the log), `write_hardware_events` (the records of a host's `HostHealth`, stamped with the host, the boot, the time and the
# machine's serial) and `machine_serial` (the serial of the inventory record a host's enrollment matches).
#
# `Hardware.Log` lists the records that match every filter of the request, newest first, after the record its page token names, at
# most its `limit` (`MAX_LOG_PAGE` for 0 or above it), and the token of the next page (the last record of this one; empty on the last
# page). It changes nothing. A refusal is `unauthorized`, `forbidden`, `invalid_request` (a host id that is no node id, a serial an
# inventory record cannot hold, a component or severity this release does not know, a page token this coordinator does not give) or
# `store_failed` (the log cannot be read).
#
# Differences from the Rust:
# - The calls are free functions. The Rust `Coordinator` holds the log, the enrollment and the operations store; here the call is
#   given the fleet's `Core` (the time and the inventory), the enrollment (`EnrolledHosts`) and the log (`HardwareLog`) it reads.
# - A refusal is raised as `HardwareRefused`, carrying the number of `HardwareRefusal`'s value, as the operator calls of the groups
#   package raise `OperatorRefused`.
# - The transport of `Hardware.Log` (its gRPC route and the status of each refusal) is step H11's.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_proto.hardware import HardwareLogRequest, HardwareLogResponse, HardwareRecord, HardwareRefusal
from hostkeeper_proto.host_health import HostHealth
from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.inventory import InventoryRecord

from hostkeeper_coordinator_fleet.caller import Caller, refusal_of
from hostkeeper_coordinator_fleet.core import Core

from hostkeeper_coordinator_groups.inventory_match import RecordIndex
from hostkeeper_coordinator_groups.seams import EnrolledHost, EnrolledHosts

from hostkeeper_coordinator_alerts.hardware_log import HardwareLog, HardwareLogError, LogFailure, query_of
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.health_bounds import HealthError, check_health


struct HardwareRefused(Copyable, Movable, Writable):
    """A call of `Hardware` refused: `number` is the value of `HardwareRefusal`."""

    var number: Int

    def __init__(out self, number: Int):
        self.number = number

    def write_to(self, mut writer: Some[Writer]):
        writer.write("refused ", self.number)


def hardware_log[
    L: HardwareLog
](caller: Caller, log: L, request: HardwareLogRequest) raises HardwareRefused -> HardwareLogResponse:
    """`Hardware.Log`: the records of the hardware event log that match every filter of `request`, newest first, after the
    record its page token names, at most its `limit` (`MAX_LOG_PAGE` for 0 or above it), and the token of the next page. Changes
    nothing.

    Raises `HardwareRefused`: `unauthorized`, `forbidden`, `invalid_request` or `store_failed`."""
    try:
        _ = caller.operator()
    except denied:
        raise HardwareRefused(refusal_of[HardwareRefusal](denied).value)
    var asked = query_of(request)
    if not asked:
        raise HardwareRefused(HardwareRefusal.HARDWARE_REFUSAL_INVALID_REQUEST)
    var query = asked.take()
    var limit = query.limit
    query.limit = limit + 1
    var page: List[Record]
    try:
        page = log.page(query)
    except why:
        error["the hardware event log could not be read", "hostkeeper_coordinator_alerts.hardware_calls"](
            Field("why", ArgStr(String(why)))
        )
        raise HardwareRefused(HardwareRefusal.HARDWARE_REFUSAL_STORE_FAILED)
    var more = len(page) > limit
    var records = List[HardwareRecord]()
    for i in range(min(len(page), limit)):
        records.append(page[i].to_proto())
    var next_page_token = String()
    if more:
        next_page_token = page[limit - 1].place().token()
    return HardwareLogResponse(records^, next_page_token^)


def machine_serial[
    B: Backend, E: EnrolledHosts
](core: Core[B], enrolled: E, host: HostId) raises HardwareLogError -> String:
    """The serial of the inventory record `host`'s enrollment matches; empty when none does, or without enrollment.

    Raises `HardwareLogError` `STORE`: the enrollment store could not be read."""
    return machine_serial_in(enrolled, core.ops.state().inventory, host)


def machine_serial_in[
    E: EnrolledHosts
](enrolled: E, inventory: List[InventoryRecord], host: HostId) raises HardwareLogError -> String:
    """`machine_serial` over the inventory `inventory` (the records the operations state held when it was read)."""
    var found: Optional[EnrolledHost]
    try:
        found = enrolled.enrolled_host(host.as_str())
    except why:
        raise HardwareLogError.store(String(why))
    if not found:
        return String()
    var index = RecordIndex(inventory)
    var at = index.matched(found.value().claims)
    if not at:
        return String()
    return index.records[at.value()].serial.copy()


def write_hardware_events[
    B: Backend, E: EnrolledHosts, L: HardwareLog
](core: Core[B], enrolled: E, log: L, host: HostId, health: HostHealth) raises HardwareLogError:
    """Writes the records of `health`, which `host` reported, to its hardware event log: each with the host, the serial of the
    inventory record its enrollment matches (empty when none does, or without enrollment), the boot of `health` and this
    coordinator's time now. A record the log holds already, by its host and `event_id`, is left as it is. Every record of `health`
    is in the log when this returns.

    Raises `HardwareLogError.REFUSED`: `health` breaks a bound (`check_health`). `HardwareLogError` `STORE`: the enrollment store or
    the log could not be read or written. Nothing is written either way."""
    try:
        check_health(health)
    except bound:
        raise HardwareLogError.refused(bound^)
    if len(health.events) == 0:
        return
    var serial = machine_serial(core, enrolled, host)
    var observed = core.ops.unix_now()
    var records = List[Record]()
    for i in range(len(health.events)):
        records.append(Record.of(host, serial, health.boot_id, observed, health.events[i]))
    try:
        log.write(records)
    except why:
        raise HardwareLogError.store(why.why)
