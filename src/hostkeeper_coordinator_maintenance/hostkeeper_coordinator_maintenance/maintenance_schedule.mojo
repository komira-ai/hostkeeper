# =============================================================================
# maintenance_schedule.mojo -- `Maintenance.Schedule`: which hosts a run takes and which it leaves out.
# =============================================================================
#
# Ports `Coordinator::maintenance_schedule` and what it stands on in crates/hostkeeper-coordinator/src/maintenance_service.rs
# (docs/design/maintenance-updates.md, sections 4.2 and 5.1). `Schedule` resolves where the run goes (the hosts named, each of
# which must be enrolled, or every enrolled host of a host group, those moving into it among them) to the hosts with something due
# of the run's kinds, as the report kept from each host's last heartbeat says (every due kind when the run names none). A host with
# nothing due, or one the coordinator has not heard since it started, is not in the run. A host is in the run and left out of it
# (`skipped`, with why) when its daemon does not announce `maintenance-v1`, when a hold stands on it for any package, or when it is
# excluded from any package; every other host in the run waits for its turn. A host that may not be ordered `macos` by its report
# (`macos_skip`) waits without `macos`, with why in `skipped_because`, and is left out with that reason when `macos` is all it has
# due of the run's kinds; a major upgrade of macOS counts as due only in a group whose `macos_major` allows one, and `xcode` is due
# on a Mac as the coordinator decides it (`due_of`). `probe` is never due, and a run that names no kind never takes it: it is named
# alone, for hosts named, and holds each of them whose last report lists `probe` on demand. A run of `probe` may name an archive of
# the Xcode store (`xcode_sha256`): the run then holds only a host whose group keeps Xcode (`xcode_keep` 1 or more) and stores the
# SHA-256, which `List`, `Get` and the answer of a `Schedule` show. The run is refused, in this order, `nothing_due` when no host
# waits, `last_host` when the hosts that wait are every host of one of their groups and the request does not say `take_last_host`,
# and `host_in_maintenance` when a host that would wait has a turn of another run that has not ended, which a `Schedule` with
# `confirm` checks on the state it stores the run in.
#
# A `Schedule` with `confirm` stores the run and audits `maintenance_schedule` in one change, with the caller's reason followed by
# `run <id>`.
#
# Differences from the Rust:
# - the call is a free function over the groups' `Coordinator`, the enrollment (`EnrolledHosts`), the `Xcode` the coordinator has
#   and the reports the maintenance package keeps (`KeptReports`: the decision's node has none), and raises a `MaintenanceRefused`;
# - the groups' tables are read once by `group_tables` for the hosts of a call, where the Rust reads the desired state for each host.
# Not here (step H11's): the gRPC service that calls it.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator_maintenance import (
    MaintenanceHost,
    MaintenanceRefusal,
    MaintenanceRun,
    ScheduleMaintenanceRequest,
    ScheduleMaintenanceResponse,
)

from hostkeeper_wire import HostId

from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import MAINTENANCE_SCHEDULE
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.maintenance_runs import Kind, Run, RunHost, Skip, Step
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpenChange, Write
from hostkeeper_coordinator_store.policy_maintenance import Maintenance

from hostkeeper_coordinator_fleet.caller import Caller, entry_proto

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.operator_host_groups import hosts_in
from hostkeeper_coordinator_groups.seams import EnrolledHost, EnrolledHosts

from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_store import Archive

from hostkeeper_coordinator_maintenance.decide_maintenance import package_skip
from hostkeeper_coordinator_maintenance.maintenance import FEATURE, KeptReports, lists_probe
from hostkeeper_coordinator_maintenance.maintenance_mac import counts_as_due, macos_skip
from hostkeeper_coordinator_maintenance.maintenance_runs import holds_turn, kind_from_proto, new_id, prune
from hostkeeper_coordinator_maintenance.maintenance_service import (
    Asked,
    MaintenanceRefused,
    Target,
    asked,
    host_proto,
    operator_of,
    ops_refusal,
    run_proto,
)
from hostkeeper_coordinator_maintenance.maintenance_tables import group_tables, table_of
from hostkeeper_coordinator_maintenance.maintenance_xcode import ArchiveRefused, due_of, require_archive, xcode_archives

comptime _R = MaintenanceRefusal


struct Seen(Copyable, Movable):
    """What the coordinator knows of a host a run may go to."""

    var id: HostId
    var group: String
    var heard: Bool
    """Whether the coordinator holds the host's last heartbeat."""
    var announced: Bool
    """Whether that heartbeat announced `maintenance-v1`."""
    var role: String
    """The host's role, as its last heartbeat said it: what a hold of a role covers when the host is in no group."""
    var due: List[Kind]
    """The kinds the kept report lists as due, each once, a major upgrade of macOS only when the host's group allows one, and
    `xcode` when the coordinator finds it due; never `probe` or `repair`."""
    var probe: Bool
    """Whether the kept report lists `probe` among the kinds the daemon runs when named."""
    var keeps_xcode: Bool
    """Whether the host's group keeps Xcode (`xcode_keep` 1 or more), which is what lets the host read the Xcode store."""
    var macos_skip: Optional[Skip]
    """Why the kept report keeps the host from being ordered `macos`."""

    def __init__(out self, var id: HostId, var group: String):
        self.id = id^
        self.group = group^
        self.heard = False
        self.announced = False
        self.role = String()
        self.due = List[Kind]()
        self.probe = False
        self.keeps_xcode = False
        self.macos_skip = Optional[Skip]()


def _has(kinds: List[Kind], kind: Kind) -> Bool:
    for i in range(len(kinds)):
        if kinds[i] == kind:
            return True
    return False


def _is_only(kinds: List[Kind], kind: Kind) -> Bool:
    return len(kinds) == 1 and kinds[0] == kind


def skip_of(seen: Seen, state: OpsState) -> Optional[Skip]:
    """Why `seen` is left out of a run, by the holds and exclusions of `state`: the first of no `maintenance-v1`, a hold of any
    package, an exclusion from any package."""
    var role = seen.role.copy()
    if seen.group.byte_length() > 0:
        role = seen.group.copy()
    if not seen.announced:
        return Optional[Skip](Skip.NO_MAINTENANCE_V1)
    return package_skip(state, seen.id.as_str(), role)


def turn_of(seen: Seen, kinds: List[Kind], checks: Bool, state: OpsState) -> Optional[RunHost]:
    """The turn of `seen` in a run of `kinds` (every kind due, when empty), by the holds and exclusions of `state`: waiting with
    the kinds due, or left out with why; none when it is not in the run (not heard since the coordinator started, or nothing due of
    the kinds). A host that may not be ordered `macos` waits without it, with why; it is left out when `macos` is all that is due of
    the kinds. A run of `probe` holds a host whose report lists it on demand, and no other; one that `checks` an Xcode archive
    holds, of those, only a host whose group keeps Xcode, whether or not the host announces `maintenance-v1`."""
    if not seen.heard or (checks and not seen.keeps_xcode):
        return Optional[RunHost]()
    var due = List[Kind]()
    if seen.announced and _is_only(kinds, Kind.PROBE):
        if not seen.probe:
            return Optional[RunHost]()
        due.append(Kind.PROBE)
    elif seen.announced:
        for i in range(len(seen.due)):
            if len(kinds) == 0 or _has(kinds, seen.due[i]):
                due.append(seen.due[i])
        if len(due) == 0:
            return Optional[RunHost]()
    else:
        due = kinds.copy()
    var skipped = skip_of(seen, state)
    var step = Step.WAITING
    if skipped:
        step = Step.SKIPPED
    if step == Step.WAITING and _has(due, Kind.MACOS) and seen.macos_skip:
        skipped = seen.macos_skip
        if _is_only(due, Kind.MACOS):
            step = Step.SKIPPED
        else:
            var rest = List[Kind]()
            for i in range(len(due)):
                if due[i] != Kind.MACOS:
                    rest.append(due[i])
            due = rest^
    var host = RunHost(seen.id.as_str(), step, 0)
    host.host_group = seen.group.copy()
    host.kinds = due^
    host.skipped_because = skipped
    return Optional[RunHost](host^)


def in_maintenance(runs: List[Run], hosts: List[RunHost], now: UInt64) -> Bool:
    """Whether a host of `hosts` that waits has a turn of one of `runs` that has not ended at `now`."""
    for h in range(len(hosts)):
        if hosts[h].step != Step.WAITING:
            continue
        for r in range(len(runs)):
            if holds_turn(runs[r], hosts[h].host_id, now):
                return True
    return False


def _rank(kind: Kind) -> Int:
    var all = Kind.all()
    for i in range(len(all)):
        if all[i] == kind:
            return i
    return len(all)


def _sorted_once(var kinds: List[Kind]) -> List[Kind]:
    """`kinds` in the order of the kinds, each once."""
    var out = List[Kind]()
    for i in range(len(kinds)):
        var at = len(out)
        var present = False
        for j in range(len(out)):
            if out[j] == kinds[i]:
                present = True
        if present:
            continue
        while at > 0 and _rank(out[at - 1]) > _rank(kinds[i]):
            at -= 1
        out.insert(at, kinds[i])
    return out^


def _seen_of[
    K: KnownReleases, H: XcodeHeld, F: StoreFs
](
    mut xcode: Xcode[K, H, F],
    kept: KeptReports,
    fleet_of: Fleet,
    tables: SMap[Maintenance],
    var placed: List[Tuple[HostId, String]],
) -> List[Seen]:
    """What the coordinator knows of each of `placed` (a host and its group as recorded)."""
    var archives = List[Archive]()
    var read = xcode_archives(xcode)
    if read:
        archives = read.take()
    var out = List[Seen]()
    for p in range(len(placed)):
        var id = placed[p][0].copy()
        var group = placed[p][1].copy()
        var node = fleet_of.node(id)
        var table = table_of(tables, group)
        var held = kept.get(id)
        var seen = Seen(id.copy(), group.copy())
        seen.heard = Bool(node)
        seen.announced = fleet_of.announced(id, String(FEATURE))
        if node:
            seen.role = node.value().role.copy()
        seen.keeps_xcode = table.xcode_keep != 0
        var due = List[Kind]()
        if held:
            ref report = held.value().report
            for i in range(len(report.due)):
                if not counts_as_due(report.due[i], table.macos_major):
                    continue
                var kind = kind_from_proto(report.due[i].kind)
                if kind and kind.value() != Kind.PROBE and kind.value() != Kind.REPAIR:
                    due.append(kind.value())
            seen.probe = lists_probe(report)
        if node and Bool(due_of(node.value(), held, table, archives)):
            due.append(Kind.XCODE)
        seen.due = _sorted_once(due^)
        seen.macos_skip = macos_skip(held)
        out.append(seen^)
    return out^


def _placed[
    B: Backend, E: EnrolledHosts
](c: Coordinator[B], enrolled: E, target: Target) raises MaintenanceRefused -> List[Tuple[HostId, String]]:
    """Each host `target` names with its group as the enrollment records it, in the order named or, for a group, of its enrolled
    hosts. Raises `unknown_group`: no group has the name. `unknown_host`: a host named is not enrolled. `store_failed`: the
    enrollment store cannot be read."""
    var out = List[Tuple[HostId, String]]()
    if target.kind == Target.GROUP:
        if not c.core.desired.held_copy().host_groups.groups.contains(target.group):
            raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_UNKNOWN_GROUP)
        var members: List[HostId]
        try:
            members = hosts_in(enrolled, GroupName.parse(target.group))
        except _:
            raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_STORE_FAILED)
        for i in range(len(members)):
            out.append((members[i].copy(), target.group.copy()))
        return out^
    for i in range(len(target.hosts)):
        var host: Optional[EnrolledHost]
        try:
            host = enrolled.enrolled_host(target.hosts[i].as_str())
        except why:
            error["an enrolled host could not be read", "hostkeeper_coordinator_maintenance.maintenance_schedule"](
                Field("why", ArgStr(String(why)))
            )
            raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_STORE_FAILED)
        if not host:
            raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_UNKNOWN_HOST)
        out.append((target.hosts[i].copy(), host.value().host_group.copy()))
    return out^


def _takes_a_last_host[
    E: EnrolledHosts
](enrolled: E, hosts: List[RunHost]) raises MaintenanceRefused -> Bool:
    """Whether the hosts of `hosts` that wait are every enrolled host of one of their groups. Raises `store_failed`: a group's
    hosts cannot be read."""
    var groups = List[String]()
    var counts = List[Int]()
    for h in range(len(hosts)):
        if hosts[h].step != Step.WAITING or hosts[h].host_group.byte_length() == 0:
            continue
        var at = 0
        while at < len(groups) and groups[at] < hosts[h].host_group:
            at += 1
        if at < len(groups) and groups[at] == hosts[h].host_group:
            counts[at] += 1
        else:
            groups.insert(at, hosts[h].host_group.copy())
            counts.insert(at, 1)
    for g in range(len(groups)):
        var name: GroupName
        try:
            name = GroupName.parse(groups[g])
        except _:
            continue
        var members: List[HostId]
        try:
            members = hosts_in(enrolled, name)
        except _:
            raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_STORE_FAILED)
        if counts[g] >= len(members):
            return True
    return False


def _by_host_id(var hosts: List[RunHost]) -> List[RunHost]:
    """`hosts` by host id."""
    var out = List[RunHost]()
    for i in range(len(hosts)):
        var at = len(out)
        while at > 0 and out[at - 1].host_id > hosts[i].host_id:
            at -= 1
        out.insert(at, hosts[i].copy())
    return out^


def _stored[
    B: Backend
](
    c: Coordinator[B], mut run: Run, var entry: AuditEntry, reason: String, now: UInt64
) raises MaintenanceRefused -> ProtoEntry:
    """Stores `run` and audits it in one change, on the state it is stored in: `host_in_maintenance` when a host that waits holds a
    turn of a run that has not ended there."""
    var open: OpenChange[B]
    try:
        open = c.core.ops.open_change(Write.BEFORE_MEMORY)
    except failed:
        raise ops_refusal(failed)
    if in_maintenance(open.state.maintenance_runs, run.hosts, now):
        c.core.ops.abandon(open^)
        raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_HOST_IN_MAINTENANCE)
    run.id = new_id(open.state.maintenance_runs, now)
    entry.reason = Optional[String](reason + " run " + run.id)
    open.state.maintenance_runs.append(run.copy())
    prune(open.state.maintenance_runs, now)
    try:
        return entry_proto(c.core.ops.land(open^, entry^))
    except failed:
        raise ops_refusal(failed)


def maintenance_schedule[
    B: Backend, E: EnrolledHosts, K: KnownReleases, H: XcodeHeld, F: StoreFs
](
    c: Coordinator[B],
    enrolled: E,
    mut xcode: Xcode[K, H, F],
    kept: KeptReports,
    caller: Caller,
    request: ScheduleMaintenanceRequest,
) raises MaintenanceRefused -> ScheduleMaintenanceResponse:
    """`Maintenance.Schedule` of `request`, by `caller`: the run as it would be, and with `confirm` stored and audited. Raises
    `unauthorized` and `forbidden`; `invalid_request` (`asked`, and an `xcode_sha256` the Xcode store does not hold);
    `window_ended`; `unknown_group`; `unknown_host`; `nothing_due`; `last_host`; `host_in_maintenance`; `store_failed` (an
    enrolled host or a group's hosts cannot be read, the Xcode store cannot be read for an `xcode_sha256`, or the run not stored);
    `audit_unavailable`."""
    var by = operator_of(caller)
    var wanted = asked(request)
    var now = c.core.ops.unix_now()
    if wanted.window_end_unix != 0 and wanted.window_end_unix <= now:
        raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_WINDOW_ENDED)
    var checks = wanted.xcode_sha256.byte_length() > 0
    if checks:
        try:
            require_archive(xcode, wanted.xcode_sha256)
        except refused:
            raise MaintenanceRefused(refused.refusal)
    var placed = _placed(c, enrolled, wanted.target)
    var seen = _seen_of(xcode, kept, c.core.fleet_state().fleet, group_tables(c.core), placed^)
    var state = c.core.ops.state()
    var turns = List[RunHost]()
    for i in range(len(seen)):
        var turn = turn_of(seen[i], wanted.kinds, checks, state)
        if turn:
            turns.append(turn.take())
    var hosts = _by_host_id(turns^)
    var waits = False
    for i in range(len(hosts)):
        if hosts[i].step == Step.WAITING:
            waits = True
    if not waits:
        raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_NOTHING_DUE)
    if not wanted.take_last_host and _takes_a_last_host(enrolled, hosts):
        raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_LAST_HOST)
    var reason = String()
    if wanted.reason:
        reason = wanted.reason.value().copy()
    var host_ids = List[String]()
    var host_group = String()
    if wanted.target.kind == Target.HOSTS:
        for i in range(len(wanted.target.hosts)):
            host_ids.append(wanted.target.hosts[i].as_str())
    else:
        host_group = wanted.target.group.copy()
    var run = Run(String(), reason.copy(), by.by_name(), now)
    run.kinds = wanted.kinds.copy()
    run.host_ids = host_ids^
    run.host_group = host_group^
    run.window_start_unix = wanted.window_start_unix
    run.window_end_unix = wanted.window_end_unix
    run.batch = wanted.batch
    run.drain_deadline_secs = wanted.drain_deadline_secs
    run.take_last_host = wanted.take_last_host
    run.xcode_sha256 = wanted.xcode_sha256.copy()
    run.hosts = hosts^
    var entry_made = Optional[ProtoEntry]()
    if wanted.confirm:
        var entry = AuditEntry.of(by, String(MAINTENANCE_SCHEDULE))
        if run.host_group.byte_length() > 0:
            entry.host_group = Optional[String](run.host_group.copy())
        entry_made = Optional[ProtoEntry](_stored(c, run, entry^, reason, now))
    elif in_maintenance(state.maintenance_runs, run.hosts, now):
        raise MaintenanceRefused(_R.MAINTENANCE_REFUSAL_HOST_IN_MAINTENANCE)
    var listed = List[MaintenanceHost]()
    for i in range(len(run.hosts)):
        listed.append(host_proto(run.hosts[i]))
    return ScheduleMaintenanceResponse(Optional[MaintenanceRun](run_proto(run, now)), listed^, entry_made^)
