# =============================================================================
# maintenance_service.mojo -- the operator's reads of the runs and their end: `Maintenance.List`, `Get` and `Cancel`, and what
# `Schedule` is asked (`asked`).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_service.rs (docs/design/maintenance-updates.md, sections 4.2 and 5.1) but for
# `Schedule` itself, which is maintenance_schedule.mojo: the request read against its rules (`asked`, `Asked`, `Target`), the run id
# (`run_id`), a run and a host as `hostkeeper.operator.v1` says them (`run_proto`, `host_proto`), and the calls `maintenance_list`,
# `maintenance_get` and `maintenance_cancel`, each with the operator's credential only. `RetryHost` and `PutBack` are
# maintenance_operator.mojo.
#
# `List`, `Get` and a `Schedule` without `confirm` change nothing and write no audit entry. `Cancel` ends a run and audits
# `maintenance_cancel` with the caller's reason followed by `run <id>`. Every time a call reads or stores is the ops store's clock.
#
# Differences from the Rust:
# - a call is a free function over the groups' `Coordinator`, and its refusal is raised as a `MaintenanceRefused` holding the number
#   of the `MaintenanceRefusal` (the fleet's calls do the same with their enums);
# - the Rust's closures of `try_change` are an open change that a refusal abandons;
# - `Denied` is read as the refusal of the service's enum by `refusal_of`.
# Not here (step H11's): the gRPC service that hands these functions the `Caller` and the decoded request.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_proto.agent_maintenance import MaintenanceKind
from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator_maintenance import (
    CancelMaintenanceRunRequest,
    CancelMaintenanceRunResponse,
    GetMaintenanceRunRequest,
    GetMaintenanceRunResponse,
    ListMaintenanceRunsRequest,
    ListMaintenanceRunsResponse,
    MaintenanceHost,
    MaintenanceHostStep,
    MaintenanceRefusal,
    MaintenanceRun,
    MaintenanceSkip,
    MaintenanceState,
    ScheduleMaintenanceRequest,
)

from hostkeeper_release.grammar import is_sha256
from hostkeeper_wire import HostId
from hostkeeper_wire.wire_report import OrderId

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import MAINTENANCE_CANCEL
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.maintenance_runs import Kind, Run, RunHost
from hostkeeper_coordinator_store.ops_store import OpenChange, Write

from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, optional_reason, refusal_of, valid_reason

from hostkeeper_coordinator_groups.coordinator import Coordinator

from hostkeeper_coordinator_maintenance.maintenance_runs import (
    cancel,
    ended_at,
    halted_groups,
    kind_from_proto,
    kind_proto,
    refused,
    shown,
    skip_proto,
    state_at,
    step_proto,
)
from hostkeeper_coordinator_fleet.bridge import run_is_repair

comptime _R = MaintenanceRefusal

comptime MAX_HOST_IDS: Int = 32
"""The most hosts a `Schedule` names."""

comptime MAX_BATCH: UInt32 = 10_000
"""The largest batch a `Schedule` names."""

comptime MAX_SECS: UInt64 = 9_223_372_036_854_775_807
"""The largest time and the longest drain deadline a `Schedule` names, in seconds: the largest a database keeps."""

comptime MAX_LIST: UInt32 = 256
"""The most runs a `List` answers, and what a `limit` of 0 asks for."""


struct MaintenanceRefused(Copyable, Movable, Writable):
    """Why a `Maintenance` call refused: the number of the `MaintenanceRefusal` it answers."""

    var number: Int

    def __init__(out self, number: Int):
        self.number = number

    def refusal(self) -> MaintenanceRefusal:
        """The refusal the call answers."""
        return MaintenanceRefusal(self.number)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("maintenance refusal ", self.number)


def invalid() -> MaintenanceRefused:
    """`invalid_request`."""
    return MaintenanceRefused(_R.MAINTENANCE_REFUSAL_INVALID_REQUEST)


def operator_of(caller: Caller) raises MaintenanceRefused -> Operator:
    """The operator `caller` is: `forbidden` for a CI token, `unauthorized` for none."""
    try:
        return caller.operator()
    except denied:
        raise MaintenanceRefused(refusal_of[MaintenanceRefusal](denied).value)


def ops_refusal(why: OpsError) -> MaintenanceRefused:
    """The refusal for a change that was not written: `audit_unavailable` when its audit line could not be appended,
    `store_failed` for any other failure (`From<OpsError>`); logged."""
    error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_maintenance.maintenance_service"](
        Field("why", ArgStr(String(why)))
    )
    if why.kind == OpsError.AUDIT_UNAVAILABLE:
        return MaintenanceRefused(_R.MAINTENANCE_REFUSAL_AUDIT_UNAVAILABLE)
    return MaintenanceRefused(_R.MAINTENANCE_REFUSAL_STORE_FAILED)


struct Target(Copyable, Movable):
    """Where a `Schedule` goes."""

    comptime HOSTS: UInt8 = 0
    """The hosts named, each once."""
    comptime GROUP: UInt8 = 1
    """Every host of the group."""

    var kind: UInt8
    var hosts: List[HostId]
    """For `HOSTS`: the ids, in the order named."""
    var group: String
    """For `GROUP`: the group's name."""

    def __init__(out self, kind: UInt8, var hosts: List[HostId], var group: String):
        self.kind = kind
        self.hosts = hosts^
        self.group = group^


struct Asked(Copyable, Movable):
    """A `Schedule` request whose every field keeps its rule."""

    var kinds: List[Kind]
    var target: Target
    var window_start_unix: UInt64
    var window_end_unix: UInt64
    var batch: Optional[UInt32]
    var drain_deadline_secs: Optional[UInt64]
    var reason: Optional[String]
    var take_last_host: Bool
    var confirm: Bool
    var xcode_sha256: String
    """The archive of the Xcode store a run of `probe` checks; empty: none."""

    def __init__(
        out self,
        var kinds: List[Kind],
        var target: Target,
        window_start_unix: UInt64,
        window_end_unix: UInt64,
        batch: Optional[UInt32],
        drain_deadline_secs: Optional[UInt64],
        var reason: Optional[String],
        take_last_host: Bool,
        confirm: Bool,
        var xcode_sha256: String,
    ):
        self.kinds = kinds^
        self.target = target^
        self.window_start_unix = window_start_unix
        self.window_end_unix = window_end_unix
        self.batch = batch
        self.drain_deadline_secs = drain_deadline_secs
        self.reason = reason^
        self.take_last_host = take_last_host
        self.confirm = confirm
        self.xcode_sha256 = xcode_sha256^


def _has(kinds: List[Kind], kind: Kind) -> Bool:
    for i in range(len(kinds)):
        if kinds[i] == kind:
            return True
    return False


def asked(request: ScheduleMaintenanceRequest) raises MaintenanceRefused -> Asked:
    """`request` read against the rules of `ScheduleMaintenanceRequest`. Raises `invalid_request`: a kind unspecified, unknown or
    named twice, or `repair` (the coordinator's own); `probe` with another kind or with `host_group`; both or neither of `host_ids`
    and `host_group`; more than `MAX_HOST_IDS` host ids, one that is not a host id or one named twice; a group name that is not one;
    a window start without an end, an end not after its start, or an end or a drain deadline above `MAX_SECS`; a batch of 0 or
    above `MAX_BATCH`; a reason that breaks its rule, or none with `confirm`; an `xcode_sha256` that is not 64 lower-case hex
    characters, or one with kinds other than exactly `probe`."""
    var kinds = List[Kind]()
    for i in range(len(request.kinds)):
        var kind = kind_from_proto(request.kinds[i])
        if not kind or kind.value() == Kind.REPAIR:
            raise invalid()
        if _has(kinds, kind.value()):
            raise invalid()
        kinds.append(kind.value())
    var has_ids = len(request.host_ids) > 0
    var has_group = request.host_group.byte_length() > 0
    var target: Target
    if has_ids and not has_group and len(request.host_ids) <= MAX_HOST_IDS:
        var ids = List[HostId]()
        for i in range(len(request.host_ids)):
            var id: HostId
            try:
                id = HostId.parse(request.host_ids[i])
            except _:
                raise invalid()
            for j in range(len(ids)):
                if ids[j] == id:
                    raise invalid()
            ids.append(id^)
        target = Target(Target.HOSTS, ids^, String())
    elif has_group and not has_ids:
        try:
            target = Target(Target.GROUP, List[HostId](), GroupName.parse(request.host_group).as_str())
        except _:
            raise invalid()
    else:
        raise invalid()
    var probe_alone = len(kinds) == 1 and kinds[0] == Kind.PROBE
    if _has(kinds, Kind.PROBE) and (len(kinds) > 1 or target.kind == Target.GROUP):
        raise invalid()
    if request.xcode_sha256.byte_length() > 0 and (not is_sha256(request.xcode_sha256) or not probe_alone):
        raise invalid()
    var start = request.window_start_unix
    var end = request.window_end_unix
    if (start != 0 and end <= start) or end > MAX_SECS:
        raise invalid()
    if request.drain_deadline_secs and request.drain_deadline_secs.value() > MAX_SECS:
        raise invalid()
    if request.batch and (request.batch.value() == 0 or request.batch.value() > MAX_BATCH):
        raise invalid()
    var reason = Optional[String]()
    if request.confirm:
        reason = valid_reason(request.reason)
        if not reason:
            raise invalid()
    else:
        var read = optional_reason(request.reason)
        if not read.valid:
            raise invalid()
        reason = read.reason.copy()
    return Asked(
        kinds^,
        target^,
        start,
        end,
        request.batch,
        request.drain_deadline_secs,
        reason^,
        request.take_last_host,
        request.confirm,
        request.xcode_sha256.copy(),
    )


def run_id(text: String) raises MaintenanceRefused -> String:
    """The run id `text`, if it is one: 1 to 64 bytes of an order id's characters."""
    if not OrderId.parse(text):
        raise invalid()
    return text.copy()


def kinds_proto(kinds: List[Kind]) -> List[MaintenanceKind]:
    """`kinds` as the proto's values."""
    var out = List[MaintenanceKind]()
    for i in range(len(kinds)):
        out.append(kind_proto(kinds[i]))
    return out^


def run_proto(run: Run, now: UInt64) -> MaintenanceRun:
    """`run` as `hostkeeper.operator.v1` says it at `now`, without its hosts."""
    var at = state_at(run, now)
    return MaintenanceRun(
        run.id.copy(),
        at.state,
        kinds_proto(run.kinds),
        run.host_ids.copy(),
        run.host_group.copy(),
        run.window_start_unix,
        run.window_end_unix,
        run.batch,
        run.drain_deadline_secs,
        run.take_last_host,
        run.reason.copy(),
        run.by.copy(),
        run.scheduled_unix,
        at.at,
        halted_groups(run),
        UInt32(len(run.hosts)),
        run.xcode_sha256.copy(),
    )


def host_proto(host: RunHost) -> MaintenanceHost:
    """`host` as `hostkeeper.operator.v1` says it: a staging turn its daemon refuses (`refused`) as `refused`, with the refusal as
    its reason."""
    var step = step_proto(host.step)
    if refused(host):
        step = MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_REFUSED)
    var skipped = MaintenanceSkip(MaintenanceSkip.MAINTENANCE_SKIP_UNSPECIFIED)
    if host.skipped_because:
        skipped = skip_proto(host.skipped_because.value())
    return MaintenanceHost(
        host.host_id.copy(),
        host.host_group.copy(),
        step,
        host.since_unix,
        kinds_proto(host.kinds),
        kinds_proto(host.applied),
        skipped,
        host.reason.copy(),
    )


def _state_known(value: Int) -> Bool:
    return value >= MaintenanceState.MAINTENANCE_STATE_SCHEDULED and value <= MaintenanceState.MAINTENANCE_STATE_WINDOW_ENDED


def maintenance_list[
    B: Backend
](c: Coordinator[B], caller: Caller, request: ListMaintenanceRunsRequest) raises MaintenanceRefused -> ListMaintenanceRunsResponse:
    """`Maintenance.List` of `request`, by `caller`: the newest runs first, in the states asked (every run when none is), at most
    `limit` of them (capped at `MAX_LIST`; 0: the cap). Raises `unauthorized` and `forbidden`; `invalid_request`: a state
    unspecified or unknown."""
    _ = operator_of(caller)
    var states = List[Int]()
    for i in range(len(request.states)):
        if not _state_known(request.states[i].value):
            raise invalid()
        states.append(request.states[i].value)
    var limit = MAX_LIST
    if request.limit != 0 and request.limit < MAX_LIST:
        limit = request.limit
    var now = c.core.ops.unix_now()
    var runs = c.core.ops.state().maintenance_runs.copy()
    var out = List[MaintenanceRun]()
    var at = len(runs)
    while at > 0 and UInt32(len(out)) < limit:
        at -= 1
        var shown_run = run_proto(runs[at], now)
        var wanted = len(states) == 0
        for s in range(len(states)):
            if states[s] == shown_run.state.value:
                wanted = True
        if wanted:
            out.append(shown_run^)
    return ListMaintenanceRunsResponse(out^)


def maintenance_get[
    B: Backend
](c: Coordinator[B], caller: Caller, request: GetMaintenanceRunRequest) raises MaintenanceRefused -> GetMaintenanceRunResponse:
    """`Maintenance.Get` of `request`, by `caller`: the run, with each of its hosts by node id. Raises `unauthorized` and
    `forbidden`; `invalid_request`: not a run id; `unknown_run`."""
    _ = operator_of(caller)
    var id = run_id(request.run_id)
    var now = c.core.ops.unix_now()
    var runs = c.core.ops.state().maintenance_runs.copy()
    for i in range(len(runs)):
        if runs[i].id == id:
            var hosts = List[MaintenanceHost]()
            for h in range(len(runs[i].hosts)):
                hosts.append(host_proto(shown(runs[i], runs[i].hosts[h], now)))
            return GetMaintenanceRunResponse(Optional[MaintenanceRun](run_proto(runs[i], now)), hosts^)
    raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_UNKNOWN_RUN)


def _cancelled(mut runs: List[Run], id: String, now: UInt64) raises MaintenanceRefused -> MaintenanceRun:
    """Cancels the run `id` of `runs` at `now`; the run as the call answers it."""
    for i in range(len(runs)):
        if runs[i].id != id:
            continue
        if run_is_repair(runs[i]):
            raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_REPAIR_RUN)
        if ended_at(runs[i], now):
            raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_RUN_ENDED)
        cancel(runs[i], now)
        return run_proto(runs[i], now)
    raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_UNKNOWN_RUN)


def maintenance_cancel[
    B: Backend
](
    c: Coordinator[B], caller: Caller, request: CancelMaintenanceRunRequest
) raises MaintenanceRefused -> CancelMaintenanceRunResponse:
    """`Maintenance.Cancel` of `request`, by `caller`: no host of the run starts from now on; a host in its turn finishes it, and
    each host that had not started ends as not reached. Raises `unauthorized` and `forbidden`; `invalid_request`: not a run id, or a
    reason that breaks its rule; `unknown_run`; `repair_run`: a repair run, which ends only when its host is put back; `run_ended`:
    it is cancelled, done or past its window; `store_failed`; `audit_unavailable`."""
    var by = operator_of(caller)
    var id = run_id(request.run_id)
    var reason = valid_reason(request.reason)
    if not reason:
        raise invalid()
    var now = c.core.ops.unix_now()
    var entry = AuditEntry.of(by, String(MAINTENANCE_CANCEL))
    entry.reason = Optional[String](reason.value() + " run " + id)
    var open: OpenChange[B]
    try:
        open = c.core.ops.open_change(Write.BEFORE_MEMORY)
    except failed:
        raise ops_refusal(failed)
    var answered = Optional[MaintenanceRun]()
    var refusal = Optional[MaintenanceRefused]()
    try:
        answered = Optional[MaintenanceRun](_cancelled(open.state.maintenance_runs, id, now))
    except e:
        refusal = Optional[MaintenanceRefused](e^)
    if refusal:
        c.core.ops.abandon(open^)
        raise refusal.take()
    try:
        var done = c.core.ops.land(open^, entry^)
        return CancelMaintenanceRunResponse(answered^, Optional[ProtoEntry](entry_proto(done)))
    except failed:
        raise ops_refusal(failed)
