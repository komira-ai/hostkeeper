# =============================================================================
# maintenance_operator.mojo -- what an operator asks of a host whose turn halted: `Maintenance.RetryHost` and `Maintenance.PutBack`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_operator.rs (docs/design/maintenance-updates.md, sections 5.4 and 5.7), each
# call with the operator's credential only. Neither call reaches the host. Each stores the act on the host's turn (`queue`: the act
# and a new try of the order that took the turn) and audits it, `maintenance_retry_host` or `maintenance_put_back`, with the host as
# the entry's `node_id`, the turn's group as its `host_group` when it has one, and the caller's reason followed by `run <id>`, in one
# change. The host's next heartbeat is then sent the order (decide_maintenance.mojo), at each heartbeat until its daemon reports the
# turn at another step; the daemon acts at most once, since it refuses an older try and a turn that is not halted. The answer is the
# host's turn as stored, still halted.
#
# A `PutBack` of a repair turn that has not drained (waiting, or staging, refused among it) has no drained service for its daemon to
# resume: the turn ends at once, done with the reason `put back before it drained` (`put_back_undrained`), and the cordon with it;
# nothing is sent to the host. A call refuses, and changes nothing, `invalid_request` for a run id, a host id or a reason that breaks
# its rule, `notes_required` for a `PutBack` with no reason (none, or only blank), `unknown_run`, `repair_run` for a `RetryHost` of a
# repair run, `run_ended` for a `RetryHost` of a run that has ended (a `PutBack` of a host still halted in such a run is taken),
# `not_in_run` for a host the run does not hold, and `not_halted` for a host whose stored step is not halted, but for a `PutBack` of
# a repair turn that has not drained. A call repeated while the host is still halted queues the act again under a newer try, in place
# of the one queued.
#
# A `PutBack` taken writes its reason to the host's hardware event log too, after the change: a `note` record by the operator
# (source `operator`, `raw` `put_back <run id>`, its message the reason cut to the record's 120 bytes by the log), so the log holds
# what was done when the host went back into service. Its id is made from the host, the run, the second, the operator and the
# reason, so the same call in one second writes one record. A note the log refuses is logged: the put back stands, and its audit
# entry holds the reason.
#
# Differences from the Rust:
# - the host's hardware log is the alerts package's, which stands above this one: the note goes through the trait `HardwareNotes`
#   (the boot the host's health names, and the write of one note), which that package implements over `write_own_records`; the note
#   is a `PutBackNote` with the fields of the Rust's `put_back_note` record. `NoNotes` is a coordinator with no log to write;
# - the id of the note is made here by `digest_id` (the Rust's, byte for byte, over komira's SHA-256), since `log_records` is the
#   alerts package's;
# - the calls are free functions over the groups' `Coordinator`, and a refusal is raised as a `MaintenanceRefused`.
# Not here (step H11's): the gRPC service that calls them.
# =============================================================================

from crypto import hex_lower_array_32, sha256
from log import ArgStr, Field, error

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator_maintenance import (
    MaintenanceHost,
    MaintenanceRefusal,
    PutBackMaintenanceHostRequest,
    PutBackMaintenanceHostResponse,
    RetryMaintenanceHostRequest,
    RetryMaintenanceHostResponse,
)

from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import MAINTENANCE_PUT_BACK, MAINTENANCE_RETRY_HOST
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.maintenance_runs import Act, Run, Step
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpenChange, Write

from hostkeeper_coordinator_fleet.bridge import run_is_repair
from hostkeeper_coordinator_fleet.caller import Caller, entry_proto, valid_reason

from hostkeeper_coordinator_groups.coordinator import Coordinator

from hostkeeper_coordinator_maintenance.maintenance_runs import ended_at, put_back_undrained, queue, shown
from hostkeeper_coordinator_maintenance.maintenance_service import (
    MaintenanceRefused,
    host_proto,
    invalid,
    operator_of,
    ops_refusal,
    run_id,
)

comptime _R = MaintenanceRefusal

comptime SOURCE_OPERATOR: StaticString = "operator"
"""The source of a record an operator's note makes (`log_records::SOURCE_OPERATOR`)."""
comptime CODE_NOTE: StaticString = "note"
"""The code of a note record (`log_records::CODE_NOTE`)."""

comptime _DIGEST_HEX: Int = 32
"""How many hex digits of a SHA-256 digest an id keeps: the first 16 bytes."""


def digest_id(prefix: String, parts: List[String]) -> String:
    """`prefix:` and the first 16 bytes of the SHA-256 of `parts` joined by NUL, in lower-case hex (`log_records::digest_id`);
    deterministic, so two coordinators make the same id."""
    var hashed = List[UInt8]()
    for place in range(len(parts)):
        if place > 0:
            hashed.append(0)
        for b in parts[place].as_bytes():
            hashed.append(b)
    var hex = hex_lower_array_32(sha256(Span(hashed)))
    return prefix + ":" + String(hex[byte=:_DIGEST_HEX])


struct NoteFailed(Copyable, Equatable, Movable, Writable):
    """Why a note could not be written to the host's log: the log's own words."""

    var why: String

    def __init__(out self, why: String):
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


struct PutBackNote(Copyable, Equatable, Movable, Writable):
    """The note of an operator's put back of a host: the fields the Rust's `put_back_note` sets of the host's log record. The log
    stamps the rest (the host's machine serial, when it was observed) and cuts the texts."""

    var host_id: String
    var event_id: String
    """`digest_id("note", [host, "put_back", run, unix, by, reason])`."""
    var time_unix: UInt64
    var boot_id: String
    """The boot the host's health names; empty when unknown."""
    var component: String
    var severity: String
    var state: String
    var source: String
    var code: String
    var message: String
    """The reason."""
    var raw: String
    """`put_back <run id>`."""
    var by: String

    def __init__(
        out self,
        var host_id: String,
        var event_id: String,
        time_unix: UInt64,
        var boot_id: String,
        var message: String,
        var raw: String,
        var by: String,
    ):
        self.host_id = host_id^
        self.event_id = event_id^
        self.time_unix = time_unix
        self.boot_id = boot_id^
        self.component = "host"
        self.severity = "info"
        self.state = "event"
        self.source = String(SOURCE_OPERATOR)
        self.code = String(CODE_NOTE)
        self.message = message^
        self.raw = raw^
        self.by = by^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.event_id == other.event_id
            and self.time_unix == other.time_unix
            and self.boot_id == other.boot_id
            and self.component == other.component
            and self.severity == other.severity
            and self.state == other.state
            and self.source == other.source
            and self.code == other.code
            and self.message == other.message
            and self.raw == other.raw
            and self.by == other.by
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.host_id, " ", self.event_id, " ", self.raw, " by ", self.by, ": ", self.message)


trait HardwareNotes(Deinitable):
    """The host's hardware event log, as a put back writes its note to it."""

    def boot_id_of(self, host: HostId) -> String:
        """The boot the last health report of `host` names; empty when the coordinator holds none."""
        ...

    def write_note(mut self, host: HostId, var note: PutBackNote) raises NoteFailed:
        """Writes `note` to the log of `host`, stamped and cut as the log does; a note already in the log (the same host and
        `event_id`) is left as it is. Raises why it could not be written."""
        ...


struct NoNotes(HardwareNotes):
    """A coordinator with no hardware log to write: a put back writes no note."""

    def __init__(out self):
        pass

    def boot_id_of(self, host: HostId) -> String:
        return String()

    def write_note(mut self, host: HostId, var note: PutBackNote) raises NoteFailed:
        pass


def put_back_note(host: HostId, run_id: String, by: String, reason: String, unix: UInt64, boot_id: String) -> PutBackNote:
    """The note of `by`'s put back of `host` in the run `run_id` at `unix` with `reason`, read in the boot `boot_id` (empty when
    unknown)."""
    var parts = List[String]()
    parts.append(host.as_str())
    parts.append("put_back")
    parts.append(run_id.copy())
    parts.append(String(unix))
    parts.append(by.copy())
    parts.append(reason.copy())
    return PutBackNote(
        host.as_str(), digest_id("note", parts), unix, boot_id.copy(), reason.copy(), "put_back " + run_id, by.copy()
    )


def _queued(
    mut state: OpsState, id: String, host: HostId, act: Act, now: UInt64, mut entry: AuditEntry
) raises MaintenanceRefused -> MaintenanceHost:
    """Queues `act` on the halted turn of `host` in the run `id` of `state`; the turn as the run shows it."""
    for r in range(len(state.maintenance_runs)):
        if state.maintenance_runs[r].id != id:
            continue
        var repair = run_is_repair(state.maintenance_runs[r])
        if act == Act.RETRY and repair:
            raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_REPAIR_RUN)
        if act == Act.RETRY and ended_at(state.maintenance_runs[r], now):
            raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_RUN_ENDED)
        var at = -1
        for h in range(len(state.maintenance_runs[r].hosts)):
            if state.maintenance_runs[r].hosts[h].host_id == host.as_str():
                at = h
                break
        if at < 0:
            raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_NOT_IN_RUN)
        var step = state.maintenance_runs[r].hosts[at].step
        if step == Step.HALTED:
            queue(state.maintenance_runs[r].hosts[at], act)
        elif act == Act.PUT_BACK and (step == Step.WAITING or step == Step.STAGING) and repair:
            put_back_undrained(state.maintenance_runs[r].hosts[at], now)
        else:
            raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_NOT_HALTED)
        ref held = state.maintenance_runs[r].hosts[at]
        if held.host_group.byte_length() > 0:
            entry.host_group = Optional[String](held.host_group.copy())
        return host_proto(shown(state.maintenance_runs[r], held, now))
    raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_UNKNOWN_RUN)


struct _Queued(Movable):
    """What `queue_act` answers: the host's turn and the audit entry of the change."""

    var host: MaintenanceHost
    var entry: ProtoEntry
    var host_id: HostId
    var run: String
    var reason: String
    var by: String
    var now: UInt64

    def __init__(
        out self,
        var host: MaintenanceHost,
        var entry: ProtoEntry,
        var host_id: HostId,
        var run: String,
        var reason: String,
        var by: String,
        now: UInt64,
    ):
        self.host = host^
        self.host_id = host_id^
        self.entry = entry^
        self.run = run^
        self.reason = reason^
        self.by = by^
        self.now = now


def _queue_act[
    B: Backend
](c: Coordinator[B], caller: Caller, run: String, host: String, reason: String, act: Act) raises MaintenanceRefused -> _Queued:
    """Queues `act` on the halted host of the run, by `caller`, and audits it in the same change. Refuses as `maintenance_retry_host`
    does, but `run_ended` only for a `Retry`."""
    var by = operator_of(caller)
    var id = run_id(run)
    var held_host: HostId
    try:
        held_host = HostId.parse(host)
    except _:
        raise invalid()
    if act == Act.PUT_BACK and reason.strip().byte_length() == 0:
        raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_NOTES_REQUIRED)
    var why = valid_reason(reason)
    if not why:
        raise invalid()
    var action = String(MAINTENANCE_RETRY_HOST)
    if act == Act.PUT_BACK:
        action = String(MAINTENANCE_PUT_BACK)
    var now = c.core.ops.unix_now()
    var entry = AuditEntry.of(by, action)
    entry.node_id = Optional[String](held_host.as_str())
    entry.reason = Optional[String](why.value() + " run " + id)
    var open: OpenChange[B]
    try:
        open = c.core.ops.open_change(Write.BEFORE_MEMORY)
    except failed:
        raise ops_refusal(failed)
    var answered = Optional[MaintenanceHost]()
    var refusal = Optional[MaintenanceRefused]()
    try:
        answered = Optional[MaintenanceHost](_queued(open.state, id, held_host, act, now, entry))
    except e:
        refusal = Optional[MaintenanceRefused](e^)
    if refusal:
        c.core.ops.abandon(open^)
        raise refusal.take()
    try:
        var done = c.core.ops.land(open^, entry^)
        return _Queued(answered.take(), entry_proto(done), held_host^, id, why.take(), by.by_name(), now)
    except failed:
        raise ops_refusal(failed)


def maintenance_retry_host[
    B: Backend
](
    c: Coordinator[B], caller: Caller, request: RetryMaintenanceHostRequest
) raises MaintenanceRefused -> RetryMaintenanceHostResponse:
    """`Maintenance.RetryHost` of `request`, by `caller`: the halted host's daemon is ordered the turn's failed step again, under a
    new try, at its next heartbeats. Raises `unauthorized` and `forbidden`; `invalid_request`: not a run id, not a host id, or a
    reason that breaks its rule; `unknown_run`; `repair_run`; `run_ended`; `not_in_run`; `not_halted`; `store_failed`;
    `audit_unavailable`."""
    var done = _queue_act(c, caller, request.run_id, request.host_id, request.reason, Act.RETRY)
    return RetryMaintenanceHostResponse(Optional[MaintenanceHost](done.host.copy()), Optional[ProtoEntry](done.entry.copy()))


def maintenance_put_back[
    B: Backend, N: HardwareNotes
](
    c: Coordinator[B], mut notes: N, caller: Caller, request: PutBackMaintenanceHostRequest
) raises MaintenanceRefused -> PutBackMaintenanceHostResponse:
    """`Maintenance.PutBack` of `request`, by `caller`: the halted host's daemon is ordered to run the drained services' `resume`
    and leave the update as far as it got, under a new try, at its next heartbeats. Taken in a run that has ended too, and for a
    host cordoned for repair, whose turn, when it has not drained (waiting, staging or refused), ends at once instead. The reason,
    the put back's notes, is written to the host's hardware event log as well. Raises `unauthorized` and `forbidden`;
    `invalid_request`: not a run id, not a host id, or a reason over 256 bytes or with a control character; `notes_required`: no
    reason, or only blank; `unknown_run`; `not_in_run`; `not_halted`; `store_failed`; `audit_unavailable`."""
    var done = _queue_act(c, caller, request.run_id, request.host_id, request.reason, Act.PUT_BACK)
    var note = put_back_note(done.host_id, done.run, done.by, done.reason, done.now, notes.boot_id_of(done.host_id))
    try:
        notes.write_note(done.host_id.copy(), note^)
    except why:
        error[
            "a put back's notes were not written to the host's log; its audit entry holds them",
            "hostkeeper_coordinator_maintenance.maintenance_operator",
        ](Field("why", ArgStr(String(why))), Field("host", ArgStr(request.host_id.copy())), Field("run", ArgStr(done.run.copy())))
    return PutBackMaintenanceHostResponse(Optional[MaintenanceHost](done.host.copy()), Optional[ProtoEntry](done.entry.copy()))
